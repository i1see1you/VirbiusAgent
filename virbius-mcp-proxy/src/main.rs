/// Entry point + CLI argument parsing for virbius-mcp-proxy.
use std::sync::Arc;
use std::time::Duration;

use dashmap::DashMap;
use tracing::{error, info, warn};
use virbius_core::EdgeInitConfig;

use virbius_mcp_proxy::audit::{AuditBackend, AuditSink};
use virbius_mcp_proxy::config::ProxyConfig;
use virbius_mcp_proxy::egress::EgressClient;
use virbius_mcp_proxy::kill_switch::{spawn_poller, KillSwitchRegistry};
use virbius_mcp_proxy::pipeline::SecurityPipeline;
use virbius_mcp_proxy::policy::{spawn_subscriber, PolicyRegistry};
use virbius_mcp_proxy::router;
use virbius_mcp_proxy::session::SessionManager;
use virbius_mcp_proxy::trace_collector::{TraceBackend, TraceCollector};
use virbius_mcp_proxy::transport::{self, AppState};
use virbius_mcp_proxy::upstream::UpstreamManager;

#[tokio::main]
async fn main() {
    // ── CLI surface: [--config <path>] [doctor|enroll …] ──
    // Parsed BEFORE tracing init so `doctor` / `enroll` output stays clean.
    let cli = virbius_mcp_proxy::cli::parse_cli();
    match &cli.command {
        virbius_mcp_proxy::cli::Command::Run => {}
        virbius_mcp_proxy::cli::Command::Doctor => {
            let cfg = ProxyConfig::load_from(cli.config_path.as_deref());
            std::process::exit(virbius_mcp_proxy::cli::doctor(cfg).await);
        }
        virbius_mcp_proxy::cli::Command::Enroll(args) => {
            let cfg = ProxyConfig::load_from(cli.config_path.as_deref());
            std::process::exit(virbius_mcp_proxy::cli::enroll(args, cfg).await);
        }
    }

    // Initialize logging. Always write to stderr: in `listen = "stdio"` mode
    // stdout carries the newline-delimited JSON-RPC stream, so a single log
    // line there corrupts the protocol channel (MCP stdio transports require
    // logs on stderr).
    tracing_subscriber::fmt()
        .with_writer(std::io::stderr)
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "virbius_mcp_proxy=info".into()),
        )
        .init();

    let cfg = ProxyConfig::load_from(cli.config_path.as_deref());
    info!(
        "virbius-mcp-proxy starting (transport={})",
        cfg.proxy.listen
    );
    if !cfg.security.failover.high_risk_fail_closed {
        warn!("security.failover.high_risk_fail_closed=false: high-risk tools may fail open when the engine is unavailable");
    }

    // Egress allowed hosts. License allowed_hosts is not wired yet; demo sets
    // VIRBIUS_EGRESS_HOSTS=wiki.internal,mail.internal. Empty list denies all.
    // Parsed BEFORE delegated init so the plane can consistency-check its
    // vault hosts against the same allowlist (§5-0).
    let egress_hosts: Vec<String> = std::env::var("VIRBIUS_EGRESS_HOSTS")
        .unwrap_or_default()
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    if egress_hosts.is_empty() {
        info!("egress allowlist empty — all egress hosts will be denied");
    } else {
        info!("egress allowlist hosts={:?}", egress_hosts);
    }

    // Delegated credential plane (v2.5-min): fail-fast startup validation,
    // global init, snapshot poller. Disabled by default; not hot-reloadable.
    if let Err(e) = virbius_mcp_proxy::delegated::init(
        cfg.delegated.enabled,
        &cfg.delegated.tenant_id,
        &cfg.delegated.kek,
        &cfg.delegated.kek_file,
        cfg.delegated_redis_url(),
        cfg.delegated.poll_interval_secs,
        cfg.delegated.ttl_secs,
        cfg.delegated.max_body_mb,
        cfg.delegated.allow_external_bind,
        &cfg.proxy.listen,
        &egress_hosts,
    ) {
        error!("delegated credential plane init failed: {e}");
        std::process::exit(1);
    }

    // Load License public key
    let pubkey_pem = load_public_key(&cfg.security.license_public_key);

    // Load fallback License JWT from file (if configured)
    let fallback_license_jwt = load_license_jwt(&cfg.security.license_file);

    // Initialize virbius-core from the environment: remote pull when
    // VIRBIUS_CONTROL_BASE_URL / VIRBIUS_APP_ID / VIRBIUS_EDGE_API_KEY are set,
    // otherwise the offline/mounted manifest at the default cache path.
    let edge_cfg = EdgeInitConfig::from_env();
    if let Err(e) = virbius_core::bootstrap::bootstrap(&edge_cfg) {
        info!("virbius-core bootstrap (non-fatal): {e}");
    }
    spawn_edge_sync(edge_cfg);

    let policies = Arc::new(PolicyRegistry::empty());

    // MVP agent kill switch: enabled when a Redis endpoint is configured and
    // not explicitly disabled. The poller fails closed until it has seen a
    // fresh Control heartbeat.
    let kill_switch_enabled = !cfg.policy_redis_url().is_empty()
        && std::env::var("VIRBIUS_KILL_SWITCH_ENABLED")
            .map(|v| !(v == "0" || v.eq_ignore_ascii_case("false")))
            .unwrap_or(true);
    let kill_switch = Arc::new(KillSwitchRegistry::new(kill_switch_enabled));
    spawn_poller(cfg.policy_redis_url().to_string(), kill_switch.clone());

    // Create session manager with TTL from config
    let mut session_mgr_inner =
        SessionManager::with_ttl(Duration::from_secs(cfg.proxy.session_ttl_secs));
    session_mgr_inner.use_policies(policies.clone());
    let session_mgr = Arc::new(session_mgr_inner);

    // Create audit sink (Kafka only; Redis Stream has been removed)
    let audit_wal = if cfg.audit.wal_dir.trim().is_empty() {
        None
    } else {
        if !cfg.audit_use_kafka() {
            error!("audit.wal_dir requires the Kafka audit backend");
            std::process::exit(2);
        }
        match virbius_mcp_proxy::audit_wal::AuditWal::open(
            virbius_mcp_proxy::audit_wal::AuditWalConfig::new(
                &cfg.audit.wal_dir,
                cfg.audit.wal_max_bytes,
                cfg.audit.wal_retention_secs,
            ),
        ) {
            Ok(wal) => {
                info!(dir = %cfg.audit.wal_dir, "audit JSONL WAL enabled");
                Some(wal)
            }
            Err(error) => {
                error!(%error, "audit WAL initialization failed");
                std::process::exit(2);
            }
        }
    };
    let audit_backend = if cfg.audit_use_kafka() {
        info!("audit backend: kafka (topic={})", cfg.audit.kafka_topic);
        AuditBackend::Kafka {
            brokers: cfg.audit.kafka_brokers.clone(),
            topic: cfg.audit.kafka_topic.clone(),
        }
    } else {
        AuditBackend::Disabled
    };
    let audit = Arc::new(AuditSink::new(
        audit_backend,
        cfg.audit.sample_rate,
        audit_wal,
    ));

    // Create trace collector (Kafka only)
    let trace_backend = if cfg.trace_use_kafka() {
        info!("trace backend: kafka (topic={})", cfg.trace.kafka_topic);
        TraceBackend::Kafka {
            brokers: cfg.trace.kafka_brokers.clone(),
            topic: cfg.trace.kafka_topic.clone(),
        }
    } else {
        TraceBackend::Disabled
    };
    let trace_collector = Arc::new(TraceCollector::new(trace_backend));
    if trace_collector.enabled() {
        info!("trace collector enabled");
    } else {
        info!("trace collector disabled");
    }

    // Create security pipeline
    let mut pipeline_inner = SecurityPipeline::new(
        pubkey_pem.clone(),
        &cfg.security.engine_url,
        cfg.security.fast_path.clone(),
        cfg.security.failover.clone(),
        cfg.fallback_policy(),
        audit.clone(),
        cfg.security.output_review.clone(),
        cfg.security.sti.clone(),
    );
    pipeline_inner.use_policies(policies.clone());
    pipeline_inner.use_kill_switch(kill_switch.clone());
    // Evaluate-token auth (P0-min): enabled when auth.control_base_url is set.
    let auth_cfg = virbius_mcp_proxy::auth::AuthConfig {
        control_base_url: cfg.auth.control_base_url.clone(),
        exchange_path: cfg.auth.exchange_path.clone(),
        timeout: std::time::Duration::from_millis(cfg.auth.exchange_timeout_ms),
        refresh_margin_percent: cfg.auth.refresh_margin_percent,
    };
    if auth_cfg.enabled() {
        info!(
            "evaluate-token auth enabled (control={})",
            cfg.auth.control_base_url
        );
        pipeline_inner.use_auth(Arc::new(virbius_mcp_proxy::auth::TokenManager::new(
            auth_cfg,
        )));
    }
    let pipeline = Arc::new(pipeline_inner);

    // Create upstream manager from normalized config (single or multi-upstream)
    let mut upstream_inner = UpstreamManager::new(cfg.proxy.upstreams.clone(), 30);
    upstream_inner.set_gates(cfg.proxy.gates());
    upstream_inner.enable_notification_logging();
    upstream_inner.use_policies(policies.clone());
    let upstream_mgr = Arc::new(upstream_inner);
    spawn_subscriber(
        cfg.policy_redis_url().to_string(),
        policies,
        cfg.proxy.gates(),
    );
    if upstream_mgr.is_single_upstream() {
        info!("single-upstream mode");
    } else {
        info!(
            "multi-upstream mode: {} upstreams",
            upstream_mgr.upstream_names().len()
        );
    }

    // Create egress client for proxying tool calls (curl/http_request)
    // to external APIs with streaming response support
    let egress_client = EgressClient::new(30, 50);

    // Egress allowed hosts parsed above (before delegated init) — reused here.

    // Transport connection ID -> logical session ID mapping
    let conn_to_session: Arc<DashMap<String, String>> = Arc::new(DashMap::new());

    // Node-level local-exec settings (P1d): mode / payload / concurrency.
    // First-wins OnceLock; tests initialize their own process-local value.
    virbius_mcp_proxy::router::init_local_exec_settings(
        virbius_mcp_proxy::router::LocalExecSettings {
            mode: match cfg.local_exec.mode.as_str() {
                "gvisor" => virbius_mcp_proxy::router::LocalExecMode::Gvisor,
                "disabled" => virbius_mcp_proxy::router::LocalExecMode::Disabled,
                other => {
                    error!(
                        "unknown local_exec.mode '{}' (expected 'disabled' or 'gvisor'); refusing to start",
                        other
                    );
                    std::process::exit(2);
                }
            },
            code_bytes: cfg.local_exec.code_bytes,
            concurrency: cfg.local_exec.concurrency_global,
        },
    );
    info!(
        "local exec: mode={} code_bytes={} concurrency={}",
        cfg.local_exec.mode, cfg.local_exec.code_bytes, cfg.local_exec.concurrency_global
    );

    // Start transport
    let listen = cfg.proxy.listen.clone();
    // Config snapshot for GET /status (operator surface): built here where the
    // full config is in scope, passed down to the HTTP transport.
    let status_info = Arc::new(virbius_mcp_proxy::transport::StatusInfo {
        started_at: std::time::Instant::now(),
        listen: cfg.proxy.listen.clone(),
        upstreams: cfg
            .proxy
            .upstreams
            .iter()
            .map(|u| {
                let target = u
                    .url
                    .clone()
                    .unwrap_or_else(|| format!("stdio:{}", u.command.clone().unwrap_or_default()));
                (u.name.clone(), target)
            })
            .collect(),
        engine_url: cfg.security.engine_url.clone(),
        control_url: cfg.security.control_base_url.clone(),
        auth_control_url: cfg.auth.control_base_url.clone(),
        audit_backend: if cfg.audit_use_kafka() {
            format!("kafka({})", cfg.audit.kafka_topic)
        } else {
            "disabled".to_string()
        },
        trace_backend: if cfg.trace_use_kafka() {
            format!("kafka({})", cfg.trace.kafka_topic)
        } else {
            "disabled".to_string()
        },
        kill_switch,
    });

    if listen == "stdio" {
        run_stdio(
            session_mgr,
            pipeline,
            upstream_mgr,
            egress_client,
            egress_hosts,
            pubkey_pem,
            fallback_license_jwt,
            trace_collector,
            conn_to_session,
        )
        .await;
    } else if listen.starts_with("tcp://") || listen.starts_with("http://") {
        let addr = listen
            .strip_prefix("tcp://")
            .or_else(|| listen.strip_prefix("http://"))
            .unwrap_or("0.0.0.0:9090");
        // Admin bearer token: optional on loopback (the only allowed bind in
        // this release); a configured-but-empty token file fails fast.
        let admin_token = match cfg.admin.read_token() {
            Ok(t) => t,
            Err(e) => {
                error!("{e}");
                std::process::exit(2);
            }
        };
        if cfg.admin.listen.is_empty() {
            info!("admin surface disabled (admin.listen is empty)");
        } else {
            info!(
                "admin surface on {} (bind: loopback-only; auth: {})",
                cfg.admin.listen,
                if admin_token.is_empty() {
                    "no token"
                } else {
                    "bearer token required"
                }
            );
        }
        run_sse(
            addr,
            session_mgr,
            pipeline,
            upstream_mgr,
            egress_client,
            egress_hosts,
            pubkey_pem,
            fallback_license_jwt,
            trace_collector,
            conn_to_session,
            status_info,
            cfg.http.simple_post_enabled,
            cfg.http.body_limit_bytes,
            cfg.admin.listen.clone(),
            admin_token,
        )
        .await;
    } else {
        error!(
            "unknown transport: {}, use 'stdio' or 'tcp://0.0.0.0:9090'",
            listen
        );
        std::process::exit(1);
    }
}

/// Run in stdio transport mode.
///
/// Reads newline-delimited JSON-RPC from stdin, writes responses to stdout.
/// Uses a fixed session_id for the single stdio connection.
#[allow(clippy::too_many_arguments)]
async fn run_stdio(
    session_mgr: Arc<SessionManager>,
    pipeline: Arc<SecurityPipeline>,
    upstream_mgr: Arc<UpstreamManager>,
    egress_client: EgressClient,
    egress_hosts: Vec<String>,
    pubkey_pem: String,
    fallback_license_jwt: String,
    trace_collector: Arc<TraceCollector>,
    conn_to_session: Arc<DashMap<String, String>>,
) {
    info!("stdio transport mode");
    let (transport, _writer_handle) = transport::StdioTransport::new();
    let mut stdin_rx = transport;

    // stdio uses a fixed session_id
    let session_id = "stdio-session".to_string();

    loop {
        match stdin_rx.recv().await {
            Some(request) => {
                let session_mgr = session_mgr.clone();
                let pipeline = pipeline.clone();
                let upstream_mgr = upstream_mgr.clone();
                let egress_client = egress_client.clone();
                let egress_hosts = egress_hosts.clone();
                let pubkey_pem = pubkey_pem.clone();
                let fallback_license_jwt = fallback_license_jwt.clone();
                let session_id = session_id.clone();
                let trace_collector = trace_collector.clone();
                let conn_to_session = conn_to_session.clone();

                tokio::spawn(async move {
                    if let Some(response) = router::route_request(
                        &request,
                        &session_id,
                        &session_mgr,
                        &upstream_mgr,
                        &pipeline,
                        &egress_client,
                        &egress_hosts,
                        &pubkey_pem,
                        &fallback_license_jwt,
                        &trace_collector,
                        &conn_to_session,
                    )
                    .await
                    {
                        // Write response to stdout
                        let json = serde_json::to_string(&response).unwrap_or_default();
                        use tokio::io::AsyncWriteExt;
                        let mut stdout = tokio::io::stdout();
                        let _ = stdout.write_all(json.as_bytes()).await;
                        let _ = stdout.write_all(b"\n").await;
                        let _ = stdout.flush().await;
                    }
                });
            }
            None => {
                info!("stdin closed, shutting down");
                break;
            }
        }
    }
}

/// Run in SSE/HTTP transport mode (axum-based).
///
/// Client-facing routes:
/// - `GET /sse` — MCP SSE server endpoint
/// - `POST /messages/?session_id=xxx` — MCP SSE message endpoint
/// - `POST /` — only when explicitly enabled (`http.simple_post_enabled`;
///   the stateless endpoint bypasses SSE session/identity binding)
///
/// `GET /status` no longer lives here: the full operator view moved to the
/// admin listener (`admin.listen`).
///
/// Also starts a background task that cleans up expired sessions every 60 seconds.
#[allow(clippy::too_many_arguments)]
async fn run_sse(
    addr: &str,
    session_mgr: Arc<SessionManager>,
    pipeline: Arc<SecurityPipeline>,
    upstream_mgr: Arc<UpstreamManager>,
    egress_client: EgressClient,
    egress_hosts: Vec<String>,
    pubkey_pem: String,
    fallback_license_jwt: String,
    trace_collector: Arc<TraceCollector>,
    conn_to_session: Arc<DashMap<String, String>>,
    status: Arc<virbius_mcp_proxy::transport::StatusInfo>,
    http_simple_post_enabled: bool,
    http_body_limit_bytes: usize,
    admin_listen: String,
    admin_token: String,
) {
    info!("SSE/HTTP transport mode on {}", addr);

    // Start background cleanup task
    let cleanup_mgr = session_mgr.clone();
    let cleanup_upstream = upstream_mgr.clone();
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_secs(60));
        loop {
            interval.tick().await;
            // Clean up expired sessions and their upstream connections
            let expired = cleanup_mgr.cleanup_expired();
            for sid in &expired {
                cleanup_upstream.remove(sid);
            }
            // Also clean up upstream connections that have been disconnected
            // (SSE stream lost) but whose sessions are still within TTL
            cleanup_upstream.cleanup_disconnected();
            if !expired.is_empty() {
                info!("cleaned up {} expired sessions", expired.len());
            }
        }
    });

    let state = AppState {
        session_mgr,
        pipeline,
        upstream_mgr,
        egress_client,
        egress_hosts: Arc::new(egress_hosts),
        public_key_pem: Arc::new(pubkey_pem),
        fallback_license_jwt: Arc::new(fallback_license_jwt),
        trace_collector,
        sse_sessions: Arc::new(DashMap::new()),
        conn_to_session,
        status,
    };

    // Admin surface (P1b): full /status on a separate, token-protected
    // listener. Disabled when `admin.listen` is empty.
    if !admin_listen.is_empty() {
        let admin_state = state.clone();
        let admin_addr = admin_listen.clone();
        let token = admin_token.clone();
        tokio::spawn(async move {
            if let Err(e) =
                virbius_mcp_proxy::transport::serve_admin(admin_addr, admin_state, token).await
            {
                error!("admin listener failed: {e}");
            }
        });
    }

    let app = transport::create_router(state, http_simple_post_enabled, http_body_limit_bytes);

    let listener = match tokio::net::TcpListener::bind(addr).await {
        Ok(l) => l,
        Err(e) => {
            error!("failed to bind {}: {}", addr, e);
            std::process::exit(1);
        }
    };

    info!("listening on {}", addr);
    if let Err(e) = axum::serve(listener, app).await {
        error!("server error: {}", e);
        std::process::exit(1);
    }
}

/// Load the Ed25519 public key PEM for License verification.
/// Periodically re-sync the edge manifest + gVisor config (remote pull when
/// configured, else the mounted/offline manifest file). `GvisorPool::apply`
/// is idempotent for unchanged config, so this only reconfigures on change.
///
/// Interval: `VIRBIUS_EDGE_SYNC_INTERVAL_SECS` (default 30; 0 disables).
/// Skipped entirely when no remote source is configured and no manifest file
/// exists (avoids log spam on nodes with no edge rules).
fn spawn_edge_sync(cfg: EdgeInitConfig) {
    let secs = std::env::var("VIRBIUS_EDGE_SYNC_INTERVAL_SECS")
        .ok()
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(30);
    if secs == 0 {
        info!("edge sync: periodic refresh disabled (VIRBIUS_EDGE_SYNC_INTERVAL_SECS=0)");
        return;
    }
    if !(cfg.remote_sync_enabled() || cfg.manifest_path().is_file()) {
        info!("edge sync: no remote config and no manifest file; periodic refresh off");
        return;
    }
    info!("edge sync: periodic refresh every {secs}s");
    tokio::spawn(async move {
        loop {
            tokio::time::sleep(Duration::from_secs(secs)).await;
            if !(cfg.remote_sync_enabled() || cfg.manifest_path().is_file()) {
                continue;
            }
            let _ = tokio::task::spawn_blocking(virbius_core::bootstrap::reload_synced).await;
        }
    });
}

fn load_public_key(path: &str) -> String {
    if path.is_empty() {
        info!("no license_public_key configured, License verification will use empty key");
        return String::new();
    }
    match std::fs::read_to_string(path) {
        Ok(pem) => {
            info!("loaded license public key from {}", path);
            pem
        }
        Err(e) => {
            error!("failed to load license public key from {}: {}", path, e);
            String::new()
        }
    }
}

/// Load a fallback License JWT from a file.
///
/// The file should contain a single line: the Ed25519-signed JWT string.
/// This JWT is used when the Agent does not pass `_meta.license_jwt` in
/// the MCP `initialize` request.
fn load_license_jwt(path: &str) -> String {
    if path.is_empty() {
        return String::new();
    }
    match std::fs::read_to_string(path) {
        Ok(content) => {
            let jwt = content.trim().to_string();
            if jwt.is_empty() {
                warn!("license_file {} is empty, no fallback license loaded", path);
                return String::new();
            }
            info!(
                "loaded fallback license JWT from {} ({} bytes)",
                path,
                jwt.len()
            );
            jwt
        }
        Err(e) => {
            warn!("failed to load license_file from {}: {}", path, e);
            String::new()
        }
    }
}
