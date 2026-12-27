/// Configuration loading (TOML file + environment variable overrides).
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::PathBuf;

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct ProxyConfig {
    #[serde(default)]
    pub proxy: ProxySection,
    #[serde(default)]
    pub security: SecuritySection,
    #[serde(default)]
    pub audit: AuditSection,
    #[serde(default)]
    pub trace: TraceSection,
    #[serde(default)]
    pub memory: MemorySection,
    /// Redis address used only to subscribe to Control's policy stream.
    /// Falls back to `audit.redis_url` when empty.
    #[serde(default)]
    pub policy: PolicyRedisSection,
    /// Delegated credential plane (v2.5-min). Disabled by default; not
    /// hot-reloadable (restart to change).
    #[serde(default)]
    pub delegated: DelegatedSection,
    /// Evaluate-token authentication (P0-min). Enabled when control_base_url
    /// is set; the proxy exchanges the license for a short-lived token.
    #[serde(default)]
    pub auth: AuthSection,
    /// Local code execution (node-level; fail-closed by default).
    #[serde(default)]
    pub local_exec: LocalExecSection,
    /// Client-facing HTTP behaviour.
    #[serde(default)]
    pub http: HttpSection,
    /// Operator surface (separate listener; never on the client port).
    #[serde(default)]
    pub admin: AdminSection,
}

/// Local code execution configuration (node-level, root-owned config).
///
/// `mode`:
/// - `"disabled"` (default) — local execution is refused everywhere
/// - `"gvisor"` — local execution runs in gVisor containers
///
/// There is no unsandboxed mode and no Landlock mode.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LocalExecSection {
    #[serde(default = "default_local_exec_mode")]
    pub mode: String,
    /// Maximum accepted code/command payload in bytes.
    #[serde(default = "default_code_bytes")]
    pub code_bytes: usize,
    /// Maximum concurrent local executions on this node (reject above).
    #[serde(default = "default_concurrency_global")]
    pub concurrency_global: usize,
}

fn default_local_exec_mode() -> String {
    "disabled".to_string()
}
fn default_code_bytes() -> usize {
    64 * 1024
}
fn default_concurrency_global() -> usize {
    8
}

impl Default for LocalExecSection {
    fn default() -> Self {
        Self {
            mode: default_local_exec_mode(),
            code_bytes: default_code_bytes(),
            concurrency_global: default_concurrency_global(),
        }
    }
}

/// Client-facing HTTP behaviour.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HttpSection {
    /// Stateless `POST /` JSON-RPC endpoint. Default false: it bypasses the
    /// SSE session/identity binding, so it stays off unless a deployment
    /// explicitly opts in.
    #[serde(default)]
    pub simple_post_enabled: bool,
    /// Maximum JSON-RPC request body in bytes (DoS baseline).
    #[serde(default = "default_body_limit_bytes")]
    pub body_limit_bytes: usize,
}

fn default_body_limit_bytes() -> usize {
    1024 * 1024
}

impl Default for HttpSection {
    fn default() -> Self {
        Self {
            simple_post_enabled: false,
            body_limit_bytes: default_body_limit_bytes(),
        }
    }
}

/// Operator surface configuration. The full `GET /status` view (license
/// summary, upstream/engine/control URLs, recent decisions) lives ONLY on
/// this listener, which defaults to loopback and can require a bearer token.
///
/// This release is **loopback-only** (fail-closed at config load): a
/// non-loopback `listen` refuses to start. Remote operators reach the
/// surface with `docker exec`, `kubectl port-forward` or an SSH tunnel —
/// none of which require a network-reachable bind.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AdminSection {
    /// Listen address, e.g. `127.0.0.1:19400` or `localhost:19400`.
    /// Empty = admin surface disabled. Non-loopback addresses are rejected
    /// at startup in this release.
    #[serde(default = "default_admin_listen")]
    pub listen: String,
    /// Path to a file holding the admin bearer token. Empty = no token
    /// required (loopback-only bind). A file that exists but is EMPTY is a
    /// configuration error (the operator asked for auth and silently got
    /// none), so it fails fast.
    #[serde(default)]
    pub token_file: String,
}

fn default_admin_listen() -> String {
    "127.0.0.1:19400".to_string()
}

impl Default for AdminSection {
    fn default() -> Self {
        Self {
            listen: default_admin_listen(),
            token_file: String::new(),
        }
    }
}

impl AdminSection {
    /// Loopback-only bind check (this release's policy), mirroring the
    /// delegated plane's `validate_bind`: prefixes stripped, IPv6 brackets
    /// stripped, hostnames resolved, unresolvable hosts fail closed.
    pub fn validate_loopback_only(&self) -> Result<(), String> {
        if self.listen.is_empty() {
            return Ok(());
        }
        let addr = self
            .listen
            .strip_prefix("tcp://")
            .or_else(|| self.listen.strip_prefix("http://"))
            .unwrap_or(&self.listen);
        let host_raw = addr.rsplit_once(':').map(|(h, _)| h).unwrap_or(addr);
        let host = host_raw.trim_start_matches('[').trim_end_matches(']');
        let ips: Vec<std::net::IpAddr> = if host.is_empty() {
            return Err(format!(
                "admin.listen '{}': missing host (this release allows loopback binds only, e.g. 127.0.0.1:19400)",
                self.listen
            ));
        } else if let Ok(ip) = host.parse::<std::net::IpAddr>() {
            vec![ip]
        } else {
            use std::net::ToSocketAddrs;
            (host, 0u16)
                .to_socket_addrs()
                .map(|it| it.map(|a| a.ip()).collect())
                .unwrap_or_default()
        };
        if ips.is_empty() {
            return Err(format!(
                "admin.listen '{}': cannot resolve bind host (fail-closed)",
                self.listen
            ));
        }
        if ips.iter().any(|ip| !ip.is_loopback()) {
            return Err(format!(
                "admin.listen '{}' resolves to a non-loopback address — this release binds the admin surface to loopback only (use docker exec / kubectl port-forward / SSH for remote access; a network bind arrives with an explicit allow_external flag in a later release)",
                self.listen
            ));
        }
        Ok(())
    }

    /// Read the admin bearer token. Empty `token_file` = no token (Ok("")).
    /// Unreadable file or a file with only whitespace = configuration error
    /// (fail-closed): the operator asked for auth and must not silently get
    /// none.
    pub fn read_token(&self) -> Result<String, String> {
        if self.token_file.is_empty() {
            return Ok(String::new());
        }
        match std::fs::read_to_string(&self.token_file) {
            Ok(raw) => {
                let token = raw.trim().to_string();
                if token.is_empty() {
                    Err(format!(
                        "admin.token_file '{}' exists but is empty — refusing to start with auth silently disabled",
                        self.token_file
                    ))
                } else {
                    Ok(token)
                }
            }
            Err(e) => Err(format!(
                "admin.token_file '{}' unreadable: {e}",
                self.token_file
            )),
        }
    }
}

/// Evaluate-token auth configuration (P0-min).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuthSection {
    /// Control-plane base URL hosting the exchange endpoint. Empty = disabled.
    #[serde(default)]
    pub control_base_url: String,
    #[serde(default = "default_auth_exchange_path")]
    pub exchange_path: String,
    #[serde(default = "default_auth_timeout_ms")]
    pub exchange_timeout_ms: u64,
    /// Refresh a cached token once this percentage of its TTL has elapsed.
    #[serde(default = "default_auth_refresh_margin")]
    pub refresh_margin_percent: u64,
}

fn default_auth_exchange_path() -> String {
    "/api/v1/auth/evaluate-token".to_string()
}
fn default_auth_timeout_ms() -> u64 {
    10_000
}
fn default_auth_refresh_margin() -> u64 {
    50
}

impl Default for AuthSection {
    fn default() -> Self {
        Self {
            control_base_url: String::new(),
            exchange_path: default_auth_exchange_path(),
            exchange_timeout_ms: default_auth_timeout_ms(),
            refresh_margin_percent: default_auth_refresh_margin(),
        }
    }
}

/// Delegated credential plane configuration (v2.5-min, A+B1 contract).
#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct DelegatedSection {
    /// Master switch. Default false = byte-identical behavior (except the
    /// local-exec ban below, which applies whenever enabled).
    #[serde(default)]
    pub enabled: bool,
    /// Deployment-pinned tenant. Must be non-empty and not "default".
    #[serde(default)]
    pub tenant_id: String,
    /// Tenant KEK, base64 (standard, padded) of exactly 32 bytes.
    /// Prefer `kek_file` (0400) over inline config.
    #[serde(default)]
    pub kek: String,
    #[serde(default)]
    pub kek_file: String,
    /// Snapshot Redis URL; falls back to `audit.redis_url` when empty.
    #[serde(default)]
    pub redis_url: String,
    #[serde(default = "default_delegated_poll")]
    pub poll_interval_secs: u64,
    #[serde(default = "default_delegated_ttl")]
    pub ttl_secs: u64,
    #[serde(default = "default_delegated_max_body_mb")]
    pub max_body_mb: usize,
    /// Explicit, audited acknowledgement of a non-loopback bind.
    #[serde(default)]
    pub allow_external_bind: bool,
}

fn default_delegated_poll() -> u64 {
    30
}
fn default_delegated_ttl() -> u64 {
    300
}
fn default_delegated_max_body_mb() -> usize {
    4
}

/// Where the proxy listens for hot-reloaded policy. Not itself hot-reloaded.
#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct PolicyRedisSection {
    #[serde(default)]
    pub redis_url: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProxySection {
    #[serde(default = "default_listen")]
    pub listen: String,
    #[serde(default = "default_upstream")]
    pub upstream_url: String,
    #[serde(default = "default_upstream_sse_path")]
    pub upstream_sse_path: String,
    #[serde(default)]
    pub upstreams: Vec<UpstreamEntry>,
    #[serde(default = "default_session_ttl_secs")]
    pub session_ttl_secs: u64,
    /// Upstream transports enabled in this deployment. Entries using a
    /// disabled transport are rejected at load time (static config) or
    /// filtered out (Control-pushed policy). Empty = all enabled.
    #[serde(default)]
    pub enabled_upstream_transports: Vec<String>,
    /// Allow Control-pushed tenant policies to define stdio upstreams.
    /// Static TOML stdio entries are always allowed. Default: `false`.
    #[serde(default)]
    pub allow_dynamic_stdio_upstreams: bool,
    /// Command allowlist for stdio upstreams (binary basename or absolute
    /// path). Empty = unrestricted (defense-in-depth, not a sandbox).
    #[serde(default)]
    pub allowed_stdio_commands: Vec<String>,
    /// Deny upstream URLs that resolve to private/loopback addresses.
    /// Default: `false` (internal deployments run on private networks).
    /// Link-local and cloud-metadata addresses are always denied.
    #[serde(default)]
    pub upstream_deny_private: bool,
}

/// Upstream MCP Server entry. One schema for static TOML and the
/// Control-pushed policy, so both sources cannot drift.
///
/// `transport`:
/// - `"auto"` (default) — try Streamable HTTP, fall back to legacy HTTP+SSE
/// - `"streamable-http"` — single-endpoint Streamable HTTP
/// - `"sse"` — legacy HTTP+SSE (2024-11-05 revision)
/// - `"stdio"` — spawn a local MCP server subprocess
///
/// HTTP-family entries use `url` (+ `http_path` / `sse_path`); stdio entries
/// use `command` (+ `args` / `env` / `cwd`). The two are mutually exclusive.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UpstreamEntry {
    pub name: String,
    #[serde(default = "default_upstream_transport")]
    pub transport: String,
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default = "default_http_path")]
    pub http_path: String,
    #[serde(default = "default_upstream_sse_path")]
    pub sse_path: String,
    /// Static extra request headers (e.g. upstream `Authorization`).
    /// Static TOML only — dynamic policy entries carrying headers are rejected.
    #[serde(default)]
    pub headers: BTreeMap<String, String>,
    #[serde(default)]
    pub command: Option<String>,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default = "default_upstream_timeout_ms")]
    pub timeout_ms: u64,
}

pub const UPSTREAM_TRANSPORTS: [&str; 4] = ["auto", "sse", "streamable-http", "stdio"];

impl Default for UpstreamEntry {
    fn default() -> Self {
        Self {
            name: String::new(),
            transport: default_upstream_transport(),
            url: None,
            http_path: default_http_path(),
            sse_path: default_upstream_sse_path(),
            headers: BTreeMap::new(),
            command: None,
            args: Vec::new(),
            env: BTreeMap::new(),
            cwd: None,
            timeout_ms: default_upstream_timeout_ms(),
        }
    }
}

impl UpstreamEntry {
    /// HTTP-family entry using the default transport (`auto`).
    pub fn http(
        name: impl Into<String>,
        url: impl Into<String>,
        sse_path: impl Into<String>,
    ) -> Self {
        Self {
            name: name.into(),
            url: Some(url.into()),
            sse_path: sse_path.into(),
            ..Self::default()
        }
    }

    pub fn is_stdio(&self) -> bool {
        self.transport == "stdio"
    }

    /// Single validation entry point, shared by static config loading and
    /// policy parsing so the two sources cannot drift.
    pub fn validate(&self) -> Result<(), String> {
        if self.name.trim().is_empty() {
            return Err("upstream name must not be empty".to_string());
        }
        if self.name.trim() == "virbius" {
            return Err(
                "upstream name 'virbius' is reserved for the local-exec namespace".to_string(),
            );
        }
        if !UPSTREAM_TRANSPORTS.contains(&self.transport.as_str()) {
            return Err(format!(
                "upstream '{}': unknown transport '{}' (expected one of {:?})",
                self.name, self.transport, UPSTREAM_TRANSPORTS
            ));
        }
        if self.timeout_ms == 0 {
            return Err(format!("upstream '{}': timeout_ms must be > 0", self.name));
        }
        match self.transport.as_str() {
            "stdio" => {
                if self.url.is_some() {
                    return Err(format!(
                        "upstream '{}': stdio entries must not set url",
                        self.name
                    ));
                }
                if !self.headers.is_empty() {
                    return Err(format!(
                        "upstream '{}': stdio entries must not set headers",
                        self.name
                    ));
                }
                if self
                    .command
                    .as_deref()
                    .map(str::trim)
                    .unwrap_or("")
                    .is_empty()
                {
                    return Err(format!(
                        "upstream '{}': stdio requires a non-empty command",
                        self.name
                    ));
                }
            }
            _ => {
                if !self.args.is_empty()
                    || !self.env.is_empty()
                    || self.cwd.is_some()
                    || self.command.is_some()
                {
                    return Err(format!(
                        "upstream '{}': transport '{}' does not accept command/args/env/cwd",
                        self.name, self.transport
                    ));
                }
                if self.url.as_deref().map(str::trim).unwrap_or("").is_empty() {
                    return Err(format!(
                        "upstream '{}': transport '{}' requires url",
                        self.name, self.transport
                    ));
                }
                if !self.http_path.starts_with('/') || !self.sse_path.starts_with('/') {
                    return Err(format!(
                        "upstream '{}': http_path and sse_path must start with '/'",
                        self.name
                    ));
                }
            }
        }
        Ok(())
    }
}

fn default_listen() -> String {
    "stdio".to_string()
}
fn default_upstream() -> String {
    "http://localhost:8080".to_string()
}
fn default_upstream_transport() -> String {
    "auto".to_string()
}
fn default_http_path() -> String {
    "/mcp".to_string()
}
fn default_upstream_timeout_ms() -> u64 {
    30_000
}

fn comma_list(raw: &str) -> Vec<String> {
    raw.split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect()
}
fn default_upstream_sse_path() -> String {
    "/sse".to_string()
}
fn default_session_ttl_secs() -> u64 {
    1800 // 30 minutes
}

impl Default for ProxySection {
    fn default() -> Self {
        Self {
            listen: default_listen(),
            upstream_url: default_upstream(),
            upstream_sse_path: default_upstream_sse_path(),
            upstreams: Vec::new(),
            session_ttl_secs: default_session_ttl_secs(),
            enabled_upstream_transports: Vec::new(),
            allow_dynamic_stdio_upstreams: false,
            allowed_stdio_commands: Vec::new(),
            upstream_deny_private: false,
        }
    }
}

/// Gate settings for upstream entries, derived from [`ProxySection`].
/// Handed to the upstream manager so Control-pushed policies are filtered
/// with the same rules as static config.
#[derive(Debug, Clone, Default)]
pub struct UpstreamGates {
    pub enabled_transports: Vec<String>,
    pub allow_dynamic_stdio: bool,
    pub allowed_stdio_commands: Vec<String>,
    pub deny_private: bool,
}

impl UpstreamGates {
    pub fn transport_enabled(&self, transport: &str) -> bool {
        self.enabled_transports.is_empty() || self.enabled_transports.iter().any(|t| t == transport)
    }

    /// Returns `true` when a stdio command is permitted by the allowlist.
    /// Empty allowlist = unrestricted.
    pub fn command_allowed(&self, command: &str) -> bool {
        if self.allowed_stdio_commands.is_empty() {
            return true;
        }
        let base = std::path::Path::new(command)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or(command);
        self.allowed_stdio_commands
            .iter()
            .any(|allowed| allowed == command || allowed == base)
    }
}

impl ProxySection {
    pub fn gates(&self) -> UpstreamGates {
        UpstreamGates {
            enabled_transports: self.enabled_upstream_transports.clone(),
            allow_dynamic_stdio: self.allow_dynamic_stdio_upstreams,
            allowed_stdio_commands: self.allowed_stdio_commands.clone(),
            deny_private: self.upstream_deny_private,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SecuritySection {
    #[serde(default = "default_control_url")]
    pub control_base_url: String,
    #[serde(default = "default_engine_url")]
    pub engine_url: String,
    #[serde(default)]
    pub license_public_key: String,
    /// Path to a file containing a License JWT (Ed25519-signed).
    /// Used as fallback when Agent does not pass `_meta.license_jwt` in `initialize`.
    #[serde(default)]
    pub license_file: String,
    #[serde(default = "default_fallback")]
    pub fallback_policy: String,
    #[serde(default)]
    pub fast_path: FastPathConfig,
    #[serde(default)]
    pub failover: FailoverConfig,
    #[serde(default)]
    pub output_review: OutputReviewConfig,
    /// STI (indirect prompt injection) check on tool returns. Independent of
    /// `output_review`: disabling `output_review` no longer disables STI.
    #[serde(default)]
    pub sti: StiReviewConfig,
}

fn default_control_url() -> String {
    "http://localhost:8080".to_string()
}
fn default_engine_url() -> String {
    "http://localhost:8082".to_string()
}

/// `scheme://host[:anyport]` -> `scheme://host:<port>` (IPv6 literals with
/// brackets keep their brackets; a bare IPv6 without brackets is not supported).
fn same_host_port(base: &str, port: &str) -> Option<String> {
    let (scheme, rest) = base.split_once("://")?;
    let host = if let Some(after) = rest.strip_prefix('[') {
        // "[ipv6]:port" — keep the bracketed literal, drop the port.
        let close = after.find(']')? + 2; // ']' position within `rest`, +1 for it
        rest.get(..close)?
    } else {
        rest.split(':').next().unwrap_or(rest)
    };
    if scheme.is_empty() || host.is_empty() {
        return None;
    }
    Some(format!("{scheme}://{host}:{port}"))
}
fn default_fallback() -> String {
    "minimum_privilege".to_string()
}

impl Default for SecuritySection {
    fn default() -> Self {
        Self {
            control_base_url: default_control_url(),
            engine_url: default_engine_url(),
            license_public_key: String::new(),
            license_file: String::new(),
            fallback_policy: default_fallback(),
            fast_path: FastPathConfig::default(),
            failover: FailoverConfig::default(),
            output_review: OutputReviewConfig::default(),
            sti: StiReviewConfig::default(),
        }
    }
}

/// Output review configuration: controls LLM content safety review of tool results.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OutputReviewConfig {
    /// Master switch for output content safety review.
    #[serde(default = "default_or_enabled")]
    pub enabled: bool,
    /// Minimum text length (in characters) to trigger LLM review.
    /// Texts shorter than this are only reviewed if risk score is high.
    #[serde(default = "default_or_min_text_length")]
    pub min_text_length: usize,
    /// Minimum session risk score to trigger LLM review regardless of text length.
    #[serde(default = "default_or_min_risk_score")]
    pub min_risk_score: u32,
    /// If true, allow tool result to pass through when engine is unavailable.
    /// If false, block the result on engine failure (fail-closed).
    #[serde(default = "default_or_fail_open")]
    pub fail_open: bool,
}

fn default_or_enabled() -> bool {
    true
}
fn default_or_min_text_length() -> usize {
    128
}
fn default_or_min_risk_score() -> u32 {
    50
}
fn default_or_fail_open() -> bool {
    true
}

impl Default for OutputReviewConfig {
    fn default() -> Self {
        Self {
            enabled: default_or_enabled(),
            min_text_length: default_or_min_text_length(),
            min_risk_score: default_or_min_risk_score(),
            fail_open: default_or_fail_open(),
        }
    }
}

/// Built-in read/retrieval tool names whose returns are treated as external data.
/// Kept in sync with engine `GuardDetectProperties.DEFAULT_TAINT_EXTERNAL_TOOLS`.
pub const DEFAULT_STI_EXTERNAL_TOOLS: &[&str] = &[
    // Network / web retrieval
    "http_get",
    "http_post",
    "http_request",
    "fetch",
    "fetch_url",
    "curl",
    "http_fetch",
    "web_fetch",
    "web_search",
    "read_url",
    "search",
    "browse",
    "browser_navigate",
    "download_url",
    // File / repository / code reading and search
    "read_file",
    "read_text_file",
    "read_multiple_files",
    "get_file_content",
    "read_repo_file",
    "search_files",
    "code_search",
    // Issues / documents / messages / databases
    "get_issue",
    "get_pull_request",
    "read_email",
    "read_messages",
    "get_document",
    "get_page",
    "db_query",
    "sql_query",
    "query_database",
];

/// Canonical tool name for external-tool lookup (mirrors engine StiTaintDetector):
/// lowercase, trimmed, namespace prefix after the last "__" or "/" stripped.
pub fn normalize_tool_name(tool_name: &str) -> String {
    let s = tool_name.trim().to_lowercase();
    let sep = match (s.rfind("__"), s.rfind('/')) {
        (Some(a), Some(b)) => Some(a.max(b)),
        (Some(a), None) => Some(a),
        (None, Some(b)) => Some(b),
        (None, None) => None,
    };
    match sep {
        Some(i) if s[i..].starts_with("__") => s[i + 2..].trim().to_string(),
        Some(i) => s[i + 1..].trim().to_string(),
        None => s,
    }
}

/// STI (indirect prompt injection) configuration for tool returns (`[security.sti]`).
///
/// Independent of `output_review`: STI can run even when `output_review.enabled=false`
/// and has its own length/risk thresholds, external-tool exemption and `fail_open`.
/// Non-whitespace check: only non-blank tool returns are considered.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StiReviewConfig {
    /// Master switch for STI tool-return checks. Default true.
    #[serde(default = "default_or_enabled")]
    pub enabled: bool,
    /// Minimum text length (in characters) for non-external tools to trigger STI.
    #[serde(default = "default_or_min_text_length")]
    pub min_text_length: usize,
    /// Minimum session risk score to trigger STI regardless of text length.
    #[serde(default = "default_or_min_risk_score")]
    pub min_risk_score: u32,
    /// If true, external data tools bypass min_text_length / min_risk_score so any
    /// non-blank external return is STI-checked. Default true.
    #[serde(default = "default_or_enabled")]
    pub external_tools_exempt: bool,
    /// Extra external-data tool names merged with `DEFAULT_STI_EXTERNAL_TOOLS`
    /// (normalized case-insensitively, namespace prefix stripped). Note: names
    /// shorter than engine `taint-min-content-length` must also be configured on
    /// the engine (`VIRBIUS_TAINT_EXTERNAL_TOOLS`) so the engine does not skip them.
    #[serde(default)]
    pub external_tools: Vec<String>,
    /// If true, allow tool result to pass when the STI endpoint fails; if false,
    /// replace it with a block message (fail-closed). Default true.
    #[serde(default = "default_or_fail_open")]
    pub fail_open: bool,
}

impl Default for StiReviewConfig {
    fn default() -> Self {
        Self {
            enabled: default_or_enabled(),
            min_text_length: default_or_min_text_length(),
            min_risk_score: default_or_min_risk_score(),
            external_tools_exempt: default_or_enabled(),
            external_tools: Vec::new(),
            fail_open: default_or_fail_open(),
        }
    }
}

impl StiReviewConfig {
    /// Whether `tool_name` is an external data source tool.
    pub fn is_external_tool(&self, tool_name: &str) -> bool {
        let norm = normalize_tool_name(tool_name);
        if norm.is_empty() {
            return false;
        }
        DEFAULT_STI_EXTERNAL_TOOLS.contains(&norm.as_str())
            || self
                .external_tools
                .iter()
                .any(|t| normalize_tool_name(t) == norm)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FastPathConfig {
    #[serde(default = "default_fp_enabled")]
    pub enabled: bool,
    #[serde(default = "default_warmup")]
    pub warmup_calls: u32,
    #[serde(default = "default_risk_threshold")]
    pub risk_threshold: u32,
}

fn default_fp_enabled() -> bool {
    true
}
fn default_warmup() -> u32 {
    5
}
fn default_risk_threshold() -> u32 {
    30
}

impl Default for FastPathConfig {
    fn default() -> Self {
        Self {
            enabled: default_fp_enabled(),
            warmup_calls: default_warmup(),
            risk_threshold: default_risk_threshold(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FailoverConfig {
    #[serde(default = "default_fail_closed")]
    pub high_risk_fail_closed: bool,
    #[serde(default = "default_fail_open")]
    pub low_risk_fail_open: bool,
    #[serde(default = "default_engine_timeout")]
    pub engine_timeout_ms: u64,
}

fn default_fail_closed() -> bool {
    true
}
fn default_fail_open() -> bool {
    false
}
fn default_engine_timeout() -> u64 {
    // A cold /v1/evaluate on the bank lab is often slower than 3s. The demo
    // proxy used to fail-closed at this default before Redis policy arrived,
    // so the decision chain recorded "engine unavailable" instead of the rule.
    10_000
}

impl Default for FailoverConfig {
    fn default() -> Self {
        Self {
            high_risk_fail_closed: default_fail_closed(),
            low_risk_fail_open: default_fail_open(),
            engine_timeout_ms: default_engine_timeout(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuditSection {
    #[serde(default)]
    pub backend: String,
    /// Shared Redis endpoint (set via `VIRBIUS_REDIS_URL`). The audit/trace
    /// bus is Kafka-only; this URL now only backs the policy hot-reload stream
    /// and the delegated-credential snapshot (each may override with its own
    /// `redis_url`).
    #[serde(default)]
    pub redis_url: String,
    #[serde(default)]
    pub kafka_brokers: String,
    #[serde(default = "default_audit_kafka_topic")]
    pub kafka_topic: String,
    #[serde(default = "default_sample_rate")]
    pub sample_rate: f64,
    #[serde(default)]
    pub wal_dir: String,
    #[serde(default = "default_audit_wal_max_bytes")]
    pub wal_max_bytes: u64,
    #[serde(default = "default_audit_wal_retention_secs")]
    pub wal_retention_secs: u64,
}

fn default_audit_kafka_topic() -> String {
    "virbius-audit-events".to_string()
}

fn default_sample_rate() -> f64 {
    1.0
}

fn default_audit_wal_max_bytes() -> u64 {
    1024 * 1024 * 1024
}

fn default_audit_wal_retention_secs() -> u64 {
    24 * 60 * 60
}

impl Default for AuditSection {
    fn default() -> Self {
        Self {
            backend: String::new(),
            redis_url: String::new(),
            kafka_brokers: String::new(),
            kafka_topic: default_audit_kafka_topic(),
            sample_rate: default_sample_rate(),
            wal_dir: String::new(),
            wal_max_bytes: default_audit_wal_max_bytes(),
            wal_retention_secs: default_audit_wal_retention_secs(),
        }
    }
}

/// Engine auth rejects a bare `/v1/evaluate`. `VIRBIUS_AUTH_CONTROL_URL` wins,
/// a config-file value wins next, and only then does `VIRBIUS_CONTROL_URL` stand
/// in for it: the demo and compose set that one for licenses but no second auth
/// URL, and the proxy then called the engine with no token and fail-opened.
fn resolve_auth_control_url(
    explicit: Option<String>,
    configured: &str,
    control: Option<String>,
) -> String {
    if let Some(v) = explicit {
        return v;
    }
    if !configured.is_empty() {
        return configured.to_string();
    }
    control
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty())
        .unwrap_or_default()
}

impl ProxyConfig {
    /// Load from TOML file if it exists, then apply environment variable overrides.
    pub fn load() -> Self {
        Self::load_from(None)
    }

    /// `explicit` is the `--config <path>` file: when given it MUST be readable
    /// and parse — a typo'd path or malformed TOML exits(2) instead of silently
    /// falling back to defaults. (The legacy search paths keep their old
    /// best-effort behaviour, but now warn when a file exists yet fails to
    /// parse, instead of quietly ignoring it.)
    pub fn load_from(explicit: Option<&std::path::Path>) -> Self {
        let mut cfg = Self::load_from_file(explicit);

        // Environment variable overrides
        if let Ok(v) = std::env::var("VIRBIUS_UPSTREAM_URL") {
            cfg.proxy.upstream_url = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_UPSTREAM_SSE_PATH") {
            cfg.proxy.upstream_sse_path = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_SESSION_TTL_SECS") {
            if let Ok(secs) = v.parse::<u64>() {
                cfg.proxy.session_ttl_secs = secs;
            }
        }
        if let Ok(v) = std::env::var("VIRBIUS_CONTROL_URL") {
            cfg.security.control_base_url = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_ENGINE_URL") {
            cfg.security.engine_url = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_LICENSE_PUBLIC_KEY") {
            cfg.security.license_public_key = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_LICENSE_FILE") {
            cfg.security.license_file = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_FALLBACK_POLICY") {
            cfg.security.fallback_policy = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_OUTPUT_REVIEW_MIN_TEXT_LENGTH") {
            if let Ok(n) = v.parse::<usize>() {
                cfg.security.output_review.min_text_length = n;
            }
        }
        if let Ok(v) = std::env::var("VIRBIUS_STI_ENABLED") {
            cfg.security.sti.enabled = v == "1" || v.eq_ignore_ascii_case("true");
        }
        if let Ok(v) = std::env::var("VIRBIUS_STI_MIN_TEXT_LENGTH") {
            if let Ok(n) = v.parse::<usize>() {
                cfg.security.sti.min_text_length = n;
            }
        }
        if let Ok(v) = std::env::var("VIRBIUS_STI_MIN_RISK_SCORE") {
            if let Ok(n) = v.parse::<u32>() {
                cfg.security.sti.min_risk_score = n;
            }
        }
        if let Ok(v) = std::env::var("VIRBIUS_STI_EXTERNAL_TOOLS_EXEMPT") {
            cfg.security.sti.external_tools_exempt = v == "1" || v.eq_ignore_ascii_case("true");
        }
        if let Ok(v) = std::env::var("VIRBIUS_STI_EXTERNAL_TOOLS") {
            cfg.security.sti.external_tools = v
                .split(',')
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .collect();
        }
        if let Ok(v) = std::env::var("VIRBIUS_STI_FAIL_OPEN") {
            cfg.security.sti.fail_open = v == "1" || v.eq_ignore_ascii_case("true");
        }
        // Local execution (node-level, fail-closed by default).
        if let Ok(v) = std::env::var("VIRBIUS_LOCAL_EXEC_MODE") {
            cfg.local_exec.mode = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_LOCAL_EXEC_CODE_BYTES") {
            if let Ok(n) = v.parse::<usize>() {
                cfg.local_exec.code_bytes = n;
            }
        }
        if let Ok(v) = std::env::var("VIRBIUS_LOCAL_EXEC_CONCURRENCY") {
            if let Ok(n) = v.parse::<usize>() {
                cfg.local_exec.concurrency_global = n;
            }
        }
        // Client HTTP + admin surface.
        if let Ok(v) = std::env::var("VIRBIUS_HTTP_SIMPLE_POST_ENABLED") {
            cfg.http.simple_post_enabled = v == "1" || v.eq_ignore_ascii_case("true");
        }
        if let Ok(v) = std::env::var("VIRBIUS_HTTP_BODY_LIMIT_BYTES") {
            if let Ok(n) = v.parse::<usize>() {
                cfg.http.body_limit_bytes = n;
            }
        }
        if let Ok(v) = std::env::var("VIRBIUS_ADMIN_LISTEN") {
            cfg.admin.listen = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_ADMIN_TOKEN_FILE") {
            cfg.admin.token_file = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_REDIS_URL") {
            cfg.audit.redis_url = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_AUDIT_BACKEND") {
            cfg.audit.backend = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_AUDIT_KAFKA_BROKERS") {
            cfg.audit.kafka_brokers = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_AUDIT_KAFKA_TOPIC") {
            cfg.audit.kafka_topic = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_AUDIT_WAL_DIR") {
            cfg.audit.wal_dir = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_AUDIT_WAL_MAX_BYTES") {
            if let Ok(n) = v.parse::<u64>() {
                cfg.audit.wal_max_bytes = n;
            }
        }
        if let Ok(v) = std::env::var("VIRBIUS_AUDIT_WAL_RETENTION_SECS") {
            if let Ok(n) = v.parse::<u64>() {
                cfg.audit.wal_retention_secs = n;
            }
        }
        if let Ok(v) = std::env::var("VIRBIUS_TRACE_BACKEND") {
            cfg.trace.backend = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_TRACE_KAFKA_BROKERS") {
            cfg.trace.kafka_brokers = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_TRACE_KAFKA_TOPIC") {
            cfg.trace.kafka_topic = v;
        }
        if let Ok(v) = std::env::var("KAFKA_BOOTSTRAP_SERVERS") {
            if cfg.audit.kafka_brokers.is_empty() {
                cfg.audit.kafka_brokers = v.clone();
            }
            if cfg.trace.kafka_brokers.is_empty() {
                cfg.trace.kafka_brokers = v;
            }
        }
        if cfg.audit.backend.is_empty() && !cfg.audit.kafka_brokers.is_empty() {
            cfg.audit.backend = "kafka".to_string();
        }
        if cfg.trace.backend.is_empty() && !cfg.trace.kafka_brokers.is_empty() {
            cfg.trace.backend = "kafka".to_string();
        }
        if let Ok(v) = std::env::var("VIRBIUS_TRANSPORT") {
            cfg.proxy.listen = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_UPSTREAMS") {
            match serde_json::from_str::<Vec<UpstreamEntry>>(&v) {
                Ok(entries) => cfg.proxy.upstreams = entries,
                Err(e) => eprintln!(
                    "warning: VIRBIUS_UPSTREAMS is not a valid upstream array ({e}); ignoring"
                ),
            }
        }
        if let Ok(v) = std::env::var("VIRBIUS_ENABLED_UPSTREAM_TRANSPORTS") {
            cfg.proxy.enabled_upstream_transports = comma_list(&v);
        }
        if let Ok(v) = std::env::var("VIRBIUS_ALLOW_DYNAMIC_STDIO_UPSTREAMS") {
            cfg.proxy.allow_dynamic_stdio_upstreams = v == "1" || v.eq_ignore_ascii_case("true");
        }
        if let Ok(v) = std::env::var("VIRBIUS_ALLOWED_STDIO_COMMANDS") {
            cfg.proxy.allowed_stdio_commands = comma_list(&v);
        }
        if let Ok(v) = std::env::var("VIRBIUS_UPSTREAM_DENY_PRIVATE") {
            cfg.proxy.upstream_deny_private = v == "1" || v.eq_ignore_ascii_case("true");
        }
        if let Ok(v) = std::env::var("VIRBIUS_POLICY_REDIS_URL") {
            cfg.policy.redis_url = v;
        }
        cfg.auth.control_base_url = resolve_auth_control_url(
            std::env::var("VIRBIUS_AUTH_CONTROL_URL").ok(),
            &cfg.auth.control_base_url,
            std::env::var("VIRBIUS_CONTROL_URL").ok(),
        );
        if let Ok(v) = std::env::var("VIRBIUS_DELEGATED_ENABLED") {
            cfg.delegated.enabled = v == "1" || v.eq_ignore_ascii_case("true");
        }
        if let Ok(v) = std::env::var("VIRBIUS_DELEGATED_TENANT_ID") {
            cfg.delegated.tenant_id = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_DELEGATED_KEK") {
            cfg.delegated.kek = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_DELEGATED_KEK_FILE") {
            cfg.delegated.kek_file = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_DELEGATED_REDIS_URL") {
            cfg.delegated.redis_url = v;
        }
        if let Ok(v) = std::env::var("VIRBIUS_DELEGATED_POLL_INTERVAL_SECS") {
            if let Ok(n) = v.parse::<u64>() {
                cfg.delegated.poll_interval_secs = n;
            }
        }
        if let Ok(v) = std::env::var("VIRBIUS_DELEGATED_TTL_SECS") {
            if let Ok(n) = v.parse::<u64>() {
                cfg.delegated.ttl_secs = n;
            }
        }
        if let Ok(v) = std::env::var("VIRBIUS_DELEGATED_MAX_BODY_MB") {
            if let Ok(n) = v.parse::<usize>() {
                cfg.delegated.max_body_mb = n;
            }
        }
        if let Ok(v) = std::env::var("VIRBIUS_DELEGATED_ALLOW_EXTERNAL_BIND") {
            cfg.delegated.allow_external_bind = v == "1" || v.eq_ignore_ascii_case("true");
        }

        // Explicit entries are an operator decision: a disabled transport or an
        // invalid entry must fail fast, never be silently ignored.
        if let Err(e) = cfg.validate_explicit_upstreams() {
            eprintln!("error: {e}");
            std::process::exit(2);
        }

        // Admin surface: loopback-only in this release. A non-loopback bind
        // is a security-relevant misconfiguration (the full /status view has
        // no auth without a token), so it refuses to start instead of
        // silently exposing the operator surface to the network.
        if let Err(e) = cfg.admin.validate_loopback_only() {
            eprintln!("error: {e}");
            std::process::exit(2);
        }

        // Normalize: with no explicit list, the legacy single-upstream fields
        // synthesize one implicit `default` entry (gate-aware).
        cfg.synthesize_implicit_upstream();

        Self::apply_base_url(&mut cfg);

        cfg
    }

    /// Validate explicitly-configured static upstreams and fail fast on a
    /// disabled transport or an invalid entry.
    fn validate_explicit_upstreams(&self) -> Result<(), String> {
        let gates = self.proxy.gates();
        for entry in &self.proxy.upstreams {
            entry
                .validate()
                .map_err(|e| format!("invalid upstream configuration: {e}"))?;
            if !gates.transport_enabled(&entry.transport) {
                return Err(format!(
                    "upstream '{}' uses transport '{}' which is disabled (enabled: {:?})",
                    entry.name, entry.transport, self.proxy.enabled_upstream_transports
                ));
            }
        }
        Ok(())
    }

    /// Synthesize the implicit `default` upstream from the legacy
    /// single-upstream fields when no explicit upstream list is configured.
    ///
    /// Unlike an explicit entry this is a fallback, not an operator decision:
    /// when deployment gates disable its transport (e.g. a policy-driven
    /// deployment restricted to `sse`), skip it with a warning instead of
    /// aborting startup — Control-pushed tenant policies are authoritative in
    /// that setup, and the built-in default would otherwise make
    /// `VIRBIUS_ENABLED_UPSTREAM_TRANSPORTS` unusable there.
    fn synthesize_implicit_upstream(&mut self) {
        if !self.proxy.upstreams.is_empty() || self.proxy.upstream_url.is_empty() {
            return;
        }
        let entry = UpstreamEntry::http(
            "default",
            self.proxy.upstream_url.clone(),
            self.proxy.upstream_sse_path.clone(),
        );
        if self.proxy.gates().transport_enabled(&entry.transport) {
            self.proxy.upstreams.push(entry);
        } else {
            // Startup diagnostic: the doctor/enroll paths call `load_from`
            // before tracing is initialized, so write to stderr directly.
            eprintln!(
                "warning: built-in default upstream 'default' uses transport '{}' which is \
                 disabled (enabled: {:?}); continuing without a static upstream \
                 (policy-provided upstreams only)",
                entry.transport, self.proxy.enabled_upstream_transports
            );
        }
    }

    /// Opt-in single-base endpoint derivation (`VIRBIUS_BASE_URL`).
    ///
    /// Setting `VIRBIUS_BASE_URL=<control base>` lets one variable stand in for
    /// three in the common single-host deployment:
    ///
    ///   - `security.control_base_url` = the base itself
    ///   - `auth.control_base_url`     = the base itself (enables evaluate-token
    ///     exchange — otherwise `VIRBIUS_AUTH_CONTROL_URL`, then
    ///     `VIRBIUS_CONTROL_URL`)
    ///   - `security.engine_url`       = `{scheme}://{host}:8082`
    ///
    /// Purely additive defaults: an explicit `VIRBIUS_CONTROL_URL`,
    /// `VIRBIUS_AUTH_CONTROL_URL`, `VIRBIUS_ENGINE_URL` or config-file value
    /// always wins; derivation only replaces values that are still the
    /// built-in defaults.
    fn apply_base_url(cfg: &mut Self) {
        let Ok(base) = std::env::var("VIRBIUS_BASE_URL") else {
            return;
        };
        let base = base.trim().trim_end_matches('/').to_string();
        if base.is_empty() {
            return;
        }
        if std::env::var_os("VIRBIUS_CONTROL_URL").is_none()
            && cfg.security.control_base_url == default_control_url()
        {
            cfg.security.control_base_url = base.clone();
        }
        if std::env::var_os("VIRBIUS_AUTH_CONTROL_URL").is_none()
            && cfg.auth.control_base_url.is_empty()
        {
            cfg.auth.control_base_url = base.clone();
        }
        if std::env::var_os("VIRBIUS_ENGINE_URL").is_none()
            && cfg.security.engine_url == default_engine_url()
        {
            if let Some(engine) = same_host_port(&base, "8082") {
                cfg.security.engine_url = engine;
            }
        }
    }

    fn load_from_file(explicit: Option<&std::path::Path>) -> Self {
        if let Some(path) = explicit {
            let shown = path.display();
            let raw = match std::fs::read_to_string(path) {
                Ok(raw) => raw,
                Err(e) => {
                    eprintln!("error: --config {shown}: cannot read: {e}");
                    std::process::exit(2);
                }
            };
            return match toml::from_str::<ProxyConfig>(&raw) {
                Ok(cfg) => cfg,
                Err(e) => {
                    eprintln!("error: --config {shown}: parse failed: {e}");
                    std::process::exit(2);
                }
            };
        }
        // Try config file paths
        let candidates = [
            PathBuf::from("virbius-mcp-proxy.toml"),
            PathBuf::from("/etc/virbius/mcp-proxy.toml"),
        ];
        for path in &candidates {
            if path.exists() {
                if let Ok(raw) = std::fs::read_to_string(path) {
                    match toml::from_str::<ProxyConfig>(&raw) {
                        Ok(cfg) => return cfg,
                        Err(e) => eprintln!(
                            "warning: config file {} exists but failed to parse ({e}); continuing with defaults",
                            path.display()
                        ),
                    }
                }
            }
        }
        Self::default()
    }

    /// Parse the fallback policy string into the enum.
    pub fn fallback_policy(&self) -> FallbackPolicy {
        match self.security.fallback_policy.as_str() {
            "default_deny" => FallbackPolicy::DefaultDeny,
            "audit_only" => FallbackPolicy::AuditOnly,
            _ => FallbackPolicy::MinimumPrivilege,
        }
    }

    /// Check if audit should use Kafka backend.
    pub fn audit_use_kafka(&self) -> bool {
        self.audit.backend == "kafka" && !self.audit.kafka_brokers.is_empty()
    }

    /// Check if trace should use Kafka backend.
    pub fn trace_use_kafka(&self) -> bool {
        self.trace.backend == "kafka" && !self.trace.kafka_brokers.is_empty()
    }

    /// Redis URL for the Control policy stream. Empty disables hot reload.
    pub fn policy_redis_url(&self) -> &str {
        if self.policy.redis_url.is_empty() {
            &self.audit.redis_url
        } else {
            &self.policy.redis_url
        }
    }

    /// Redis URL for the delegated credential snapshot. Empty falls back to
    /// `audit.redis_url` (same default as the policy stream).
    pub fn delegated_redis_url(&self) -> &str {
        if self.delegated.redis_url.is_empty() {
            &self.audit.redis_url
        } else {
            &self.delegated.redis_url
        }
    }
}

/// Fallback strategy when no License is provided.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FallbackPolicy {
    MinimumPrivilege,
    DefaultDeny,
    AuditOnly,
}

/// High-risk tools that are always blocked without a License.
///
/// Local exec (`virbius__*`) is gated separately by the canonical-grant
/// check, so only generic upstream tool names live here.
pub const HIGH_RISK_TOOLS: &[&str] = &[
    "read_file",
    "write_file",
    "delete_file",
    "curl",
    "http_request",
    "fetch",
    "read_secret",
    "write_secret",
    "sql_query",
    "database_query",
];

/// Trace collection configuration (decision chain audit).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TraceSection {
    #[serde(default)]
    pub backend: String,
    #[serde(default)]
    pub kafka_brokers: String,
    #[serde(default = "default_trace_kafka_topic")]
    pub kafka_topic: String,
    /// Enable/disable trace collection.
    #[serde(default = "default_trace_enabled")]
    pub enabled: bool,
}

fn default_trace_kafka_topic() -> String {
    "virbius-trace-events".to_string()
}

fn default_trace_enabled() -> bool {
    true
}

impl Default for TraceSection {
    fn default() -> Self {
        Self {
            backend: String::new(),
            kafka_brokers: String::new(),
            kafka_topic: default_trace_kafka_topic(),
            enabled: default_trace_enabled(),
        }
    }
}

/// Memory Interceptor configuration (proxy-side override).
///
/// This section is optional; the primary configuration is in the
/// edge manifest (virbius-core SdkConfig).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MemorySection {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default = "default_memory_max_entry_size")]
    pub max_entry_size: usize,
    #[serde(default)]
    pub tool_patterns: Vec<String>,
}

fn default_memory_max_entry_size() -> usize {
    4096
}

impl Default for MemorySection {
    fn default() -> Self {
        Self {
            enabled: false,
            max_entry_size: default_memory_max_entry_size(),
            tool_patterns: vec![],
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn output_review_default_min_text_length_is_128() {
        assert_eq!(OutputReviewConfig::default().min_text_length, 128);
        // Missing field in TOML or policy JSON also falls back to 128
        let from_empty: OutputReviewConfig = serde_json::from_str("{}").unwrap();
        assert_eq!(from_empty.min_text_length, 128);
        let explicit: OutputReviewConfig =
            serde_json::from_str(r#"{"min_text_length":512}"#).unwrap();
        assert_eq!(explicit.min_text_length, 512);
    }

    #[test]
    fn sti_review_config_defaults_and_external_matching() {
        let cfg = StiReviewConfig::default();
        assert!(cfg.enabled);
        assert_eq!(cfg.min_text_length, 128);
        assert_eq!(cfg.min_risk_score, 50);
        assert!(cfg.external_tools_exempt);
        assert!(cfg.external_tools.is_empty());
        assert!(cfg.fail_open);

        let from_empty: StiReviewConfig = serde_json::from_str("{}").unwrap();
        assert!(from_empty.enabled && from_empty.external_tools_exempt);
        assert_eq!(from_empty.min_text_length, 128);

        assert!(cfg.is_external_tool("read_file"));
        assert!(cfg.is_external_tool("fetch_url"));
        assert!(cfg.is_external_tool(" FETCH_URL "));
        assert!(cfg.is_external_tool("mcp__filesystem__read_text_file"));
        assert!(cfg.is_external_tool("fs/read_url"));
        assert!(!cfg.is_external_tool("write_file"));
        assert!(!cfg.is_external_tool("send_email"));

        let custom = StiReviewConfig {
            external_tools: vec![" My_Corp_Fetch ".into(), "".into()],
            ..cfg
        };
        assert!(custom.is_external_tool("mcp__x__my_corp_fetch"));
        assert!(custom.is_external_tool("read_file")); // defaults not dropped
    }

    #[test]
    fn sti_review_env_overrides_and_toml() {
        let toml_str = r#"
[security.sti]
enabled = false
min_text_length = 64
min_risk_score = 80
external_tools_exempt = false
external_tools = ["foo_fetch", "bar_read"]
fail_open = false
"#;
        let cfg: ProxyConfig = toml::from_str(toml_str).unwrap();
        assert!(!cfg.security.sti.enabled);
        assert_eq!(cfg.security.sti.min_text_length, 64);
        assert_eq!(cfg.security.sti.min_risk_score, 80);
        assert!(!cfg.security.sti.external_tools_exempt);
        assert_eq!(
            cfg.security.sti.external_tools,
            vec!["foo_fetch", "bar_read"]
        );
        assert!(!cfg.security.sti.fail_open);

        std::env::set_var("VIRBIUS_STI_ENABLED", "true");
        std::env::set_var("VIRBIUS_STI_MIN_TEXT_LENGTH", "32");
        std::env::set_var("VIRBIUS_STI_MIN_RISK_SCORE", "25");
        std::env::set_var("VIRBIUS_STI_EXTERNAL_TOOLS_EXEMPT", "true");
        std::env::set_var("VIRBIUS_STI_EXTERNAL_TOOLS", " a_tool , b_tool ,, ");
        std::env::set_var("VIRBIUS_STI_FAIL_OPEN", "true");
        let loaded = ProxyConfig::load_from(None);
        std::env::remove_var("VIRBIUS_STI_ENABLED");
        std::env::remove_var("VIRBIUS_STI_MIN_TEXT_LENGTH");
        std::env::remove_var("VIRBIUS_STI_MIN_RISK_SCORE");
        std::env::remove_var("VIRBIUS_STI_EXTERNAL_TOOLS_EXEMPT");
        std::env::remove_var("VIRBIUS_STI_EXTERNAL_TOOLS");
        std::env::remove_var("VIRBIUS_STI_FAIL_OPEN");

        assert!(loaded.security.sti.enabled);
        assert_eq!(loaded.security.sti.min_text_length, 32);
        assert_eq!(loaded.security.sti.min_risk_score, 25);
        assert!(loaded.security.sti.external_tools_exempt);
        assert_eq!(loaded.security.sti.external_tools, vec!["a_tool", "b_tool"]);
        assert!(loaded.security.sti.fail_open);
    }

    #[test]
    fn test_same_host_port() {
        assert_eq!(
            same_host_port("http://127.0.0.1:8080", "8082").as_deref(),
            Some("http://127.0.0.1:8082")
        );
        assert_eq!(
            same_host_port("https://virbius.example.com", "8082").as_deref(),
            Some("https://virbius.example.com:8082")
        );
        assert_eq!(
            same_host_port("http://[::1]:9000", "8082").as_deref(),
            Some("http://[::1]:8082")
        );
        assert_eq!(same_host_port("garbage", "8082"), None);
    }

    // Single test: it mutates process env. (Explicit env vars are applied by
    // load_from()'s override section BEFORE apply_base_url runs; here we set
    // the field directly to emulate that, then assert derivation never
    // overwrites an explicitly-configured value.)
    #[test]
    fn test_apply_base_url_derives_and_respects_explicit() {
        // Derived: all three endpoints follow the base when still at defaults.
        std::env::set_var("VIRBIUS_BASE_URL", "http://10.0.0.9:8080/");
        let mut cfg = ProxyConfig::default();
        ProxyConfig::apply_base_url(&mut cfg);
        assert_eq!(cfg.security.control_base_url, "http://10.0.0.9:8080");
        assert_eq!(cfg.auth.control_base_url, "http://10.0.0.9:8080");
        assert_eq!(cfg.security.engine_url, "http://10.0.0.9:8082");

        // Explicit env wins over derivation: the override section already
        // applied the values, and apply_base_url must not touch them.
        std::env::set_var("VIRBIUS_ENGINE_URL", "http://elsewhere:9999");
        std::env::set_var("VIRBIUS_AUTH_CONTROL_URL", "http://auth:1234");
        let mut cfg = ProxyConfig::default();
        cfg.security.engine_url = "http://elsewhere:9999".to_string(); // as load() would
        cfg.auth.control_base_url = "http://auth:1234".to_string(); // as load() would
        ProxyConfig::apply_base_url(&mut cfg);
        assert_eq!(cfg.security.engine_url, "http://elsewhere:9999");
        assert_eq!(cfg.auth.control_base_url, "http://auth:1234");
        assert_eq!(cfg.security.control_base_url, "http://10.0.0.9:8080");

        // Explicit config-file value (non-default) wins too.
        let mut cfg = ProxyConfig::default();
        cfg.security.control_base_url = "http://from-file:7777".to_string();
        ProxyConfig::apply_base_url(&mut cfg);
        assert_eq!(cfg.security.control_base_url, "http://from-file:7777");

        // No base set -> nothing derived.
        std::env::remove_var("VIRBIUS_BASE_URL");
        std::env::remove_var("VIRBIUS_ENGINE_URL");
        std::env::remove_var("VIRBIUS_AUTH_CONTROL_URL");
        let mut cfg = ProxyConfig::default();
        ProxyConfig::apply_base_url(&mut cfg);
        assert_eq!(cfg.security.control_base_url, default_control_url());
        assert!(cfg.auth.control_base_url.is_empty());
    }

    #[test]
    fn auth_control_url_falls_back_to_control_url() {
        // Unset auth URL and no config-file value: the control URL stands in.
        assert_eq!(
            resolve_auth_control_url(None, "", Some("http://control:8080".to_string())),
            "http://control:8080"
        );
        // Whitespace is trimmed, and a blank control URL derives nothing.
        assert_eq!(
            resolve_auth_control_url(None, "", Some("  http://control:8080  ".to_string())),
            "http://control:8080"
        );
        assert_eq!(
            resolve_auth_control_url(None, "", Some("   ".to_string())),
            ""
        );
        assert_eq!(resolve_auth_control_url(None, "", None), "");
    }

    #[test]
    fn explicit_auth_control_url_wins_over_control_url() {
        assert_eq!(
            resolve_auth_control_url(
                Some("http://auth:1".to_string()),
                "",
                Some("http://control:2".to_string())
            ),
            "http://auth:1"
        );
        // A config-file value beats the fallback too.
        assert_eq!(
            resolve_auth_control_url(None, "http://file:3", Some("http://control:2".to_string())),
            "http://file:3"
        );
    }

    #[test]
    fn test_default_config_values() {
        let cfg = ProxyConfig::default();
        assert_eq!(cfg.proxy.listen, "stdio");
        assert_eq!(cfg.proxy.upstream_url, "http://localhost:8080");
        assert_eq!(cfg.proxy.upstream_sse_path, "/sse");
        assert_eq!(cfg.proxy.session_ttl_secs, 1800);
        assert!(cfg.proxy.upstreams.is_empty());
    }

    #[test]
    fn test_default_security_values() {
        let cfg = ProxyConfig::default();
        assert_eq!(cfg.security.control_base_url, "http://localhost:8080");
        assert_eq!(cfg.security.engine_url, "http://localhost:8082");
        assert!(cfg.security.license_public_key.is_empty());
        assert!(cfg.security.license_file.is_empty());
        assert_eq!(cfg.security.fallback_policy, "minimum_privilege");
        assert!(cfg.security.fast_path.enabled);
        assert_eq!(cfg.security.fast_path.warmup_calls, 5);
        assert_eq!(cfg.security.fast_path.risk_threshold, 30);
        assert!(cfg.security.failover.high_risk_fail_closed);
        assert!(!cfg.security.failover.low_risk_fail_open);
        assert_eq!(cfg.security.failover.engine_timeout_ms, 10_000);
    }

    #[test]
    fn test_default_audit_values() {
        let cfg = ProxyConfig::default();
        assert!(cfg.audit.backend.is_empty());
        assert!(cfg.audit.redis_url.is_empty());
        assert!(cfg.audit.kafka_brokers.is_empty());
        assert_eq!(cfg.audit.kafka_topic, "virbius-audit-events");
        assert!((cfg.audit.sample_rate - 1.0).abs() < f64::EPSILON);
        assert!(cfg.audit.wal_dir.is_empty());
        assert_eq!(cfg.audit.wal_max_bytes, 1024 * 1024 * 1024);
        assert_eq!(cfg.audit.wal_retention_secs, 24 * 60 * 60);
    }

    #[test]
    fn test_default_trace_values() {
        let cfg = ProxyConfig::default();
        assert!(cfg.trace.backend.is_empty());
        assert!(cfg.trace.kafka_brokers.is_empty());
        assert_eq!(cfg.trace.kafka_topic, "virbius-trace-events");
        assert!(cfg.trace.enabled);
    }

    #[test]
    fn test_default_memory_values() {
        let cfg = ProxyConfig::default();
        assert!(!cfg.memory.enabled);
        assert_eq!(cfg.memory.max_entry_size, 4096);
        assert!(cfg.memory.tool_patterns.is_empty());
    }

    #[test]
    fn test_fallback_policy_parsing() {
        let mut cfg = ProxyConfig::default();

        cfg.security.fallback_policy = "minimum_privilege".to_string();
        assert_eq!(cfg.fallback_policy(), FallbackPolicy::MinimumPrivilege);

        cfg.security.fallback_policy = "default_deny".to_string();
        assert_eq!(cfg.fallback_policy(), FallbackPolicy::DefaultDeny);

        cfg.security.fallback_policy = "audit_only".to_string();
        assert_eq!(cfg.fallback_policy(), FallbackPolicy::AuditOnly);

        cfg.security.fallback_policy = "unknown_value".to_string();
        assert_eq!(cfg.fallback_policy(), FallbackPolicy::MinimumPrivilege);

        cfg.security.fallback_policy = "".to_string();
        assert_eq!(cfg.fallback_policy(), FallbackPolicy::MinimumPrivilege);
    }

    #[test]
    fn test_implicit_default_upstream_respects_transport_gates() {
        // All transports enabled: legacy single-upstream fields synthesize the
        // implicit default entry as before.
        let mut cfg = ProxyConfig::default();
        cfg.synthesize_implicit_upstream();
        assert_eq!(cfg.proxy.upstreams.len(), 1);
        assert_eq!(cfg.proxy.upstreams[0].name, "default");
        assert_eq!(cfg.proxy.upstreams[0].transport, "auto");

        // sse-only deployment gate: the implicit default (auto) is skipped
        // instead of aborting startup, so policy-driven deployments (which
        // receive upstreams from Control) still boot.
        let mut cfg = ProxyConfig::default();
        cfg.proxy.enabled_upstream_transports = vec!["sse".to_string()];
        cfg.synthesize_implicit_upstream();
        assert!(cfg.proxy.upstreams.is_empty());

        // No single-upstream fallback configured -> nothing synthesized.
        let mut cfg = ProxyConfig::default();
        cfg.proxy.upstream_url = String::new();
        cfg.synthesize_implicit_upstream();
        assert!(cfg.proxy.upstreams.is_empty());

        // Explicit upstream lists are never touched by synthesis.
        let mut cfg = ProxyConfig::default();
        cfg.proxy.upstreams = vec![UpstreamEntry::http("mine", "http://127.0.0.1:1", "/sse")];
        cfg.synthesize_implicit_upstream();
        assert_eq!(cfg.proxy.upstreams.len(), 1);
        assert_eq!(cfg.proxy.upstreams[0].name, "mine");
    }

    #[test]
    fn test_explicit_upstream_with_disabled_transport_is_rejected() {
        let mut cfg = ProxyConfig::default();
        cfg.proxy.enabled_upstream_transports = vec!["sse".to_string()];
        cfg.proxy.upstreams = vec![UpstreamEntry::http("mine", "http://127.0.0.1:1", "/sse")];

        let err = cfg
            .validate_explicit_upstreams()
            .expect_err("auto entry must be rejected by an sse-only gate");
        assert!(err.contains("disabled"), "unexpected error: {err}");

        cfg.proxy.enabled_upstream_transports = vec!["auto".to_string()];
        assert!(cfg.validate_explicit_upstreams().is_ok());
    }

    #[test]
    fn test_fallback_policy_enum_debug_clone() {
        let p = FallbackPolicy::DefaultDeny;
        assert_eq!(format!("{:?}", p), "DefaultDeny");
        let cloned = p;
        assert_eq!(cloned, FallbackPolicy::DefaultDeny);
    }

    #[test]
    fn test_audit_use_kafka() {
        let mut cfg = ProxyConfig::default();
        assert!(!cfg.audit_use_kafka());

        cfg.audit.backend = "kafka".to_string();
        // backend=kafka but no brokers → false
        assert!(!cfg.audit_use_kafka());

        cfg.audit.kafka_brokers = "kafka-1:9092".to_string();
        assert!(cfg.audit_use_kafka());
    }

    #[test]
    fn test_trace_use_kafka() {
        let mut cfg = ProxyConfig::default();
        assert!(!cfg.trace_use_kafka());

        cfg.trace.backend = "kafka".to_string();
        assert!(!cfg.trace_use_kafka());

        cfg.trace.kafka_brokers = "kafka-1:9092".to_string();
        assert!(cfg.trace_use_kafka());
    }

    #[test]
    fn test_high_risk_tools_contains_generic_high_risk() {
        assert!(HIGH_RISK_TOOLS.contains(&"curl"));
        assert!(HIGH_RISK_TOOLS.contains(&"read_file"));
        assert!(HIGH_RISK_TOOLS.contains(&"delete_file"));
        assert!(HIGH_RISK_TOOLS.contains(&"sql_query"));
    }

    #[test]
    fn test_high_risk_tools_not_contains_low_risk() {
        assert!(!HIGH_RISK_TOOLS.contains(&"shell"));
        assert!(!HIGH_RISK_TOOLS.contains(&"execute_python"));
        assert!(!HIGH_RISK_TOOLS.contains(&"read_file_info"));
        assert!(!HIGH_RISK_TOOLS.contains(&"list_files"));
        assert!(!HIGH_RISK_TOOLS.contains(&"search"));
    }

    #[test]
    fn test_upstream_entry_defaults() {
        let entry = UpstreamEntry {
            name: "test".to_string(),
            url: Some("http://localhost:8001".to_string()),
            sse_path: "/sse".to_string(),
            ..Default::default()
        };
        assert_eq!(entry.name, "test");
        assert_eq!(entry.sse_path, "/sse");
        assert_eq!(entry.transport, "auto");
        assert_eq!(entry.http_path, "/mcp");
        assert_eq!(entry.timeout_ms, 30_000);
        entry.validate().expect("valid http entry");
    }

    #[test]
    fn test_upstream_entry_validation_matrix() {
        // HTTP entry needs a url.
        let missing_url = UpstreamEntry {
            name: "x".into(),
            ..Default::default()
        };
        assert!(missing_url.validate().is_err());

        // HTTP entry must not carry stdio fields.
        let mixed = UpstreamEntry {
            name: "x".into(),
            url: Some("http://mcp:8080".into()),
            command: Some("npx".into()),
            ..Default::default()
        };
        assert!(mixed.validate().is_err());

        // stdio needs a command and must not set url.
        let stdio_ok = UpstreamEntry {
            name: "fs".into(),
            transport: "stdio".into(),
            command: Some("npx".into()),
            args: vec!["-y".into(), "server-filesystem".into()],
            ..Default::default()
        };
        stdio_ok.validate().expect("valid stdio entry");

        let stdio_no_cmd = UpstreamEntry {
            name: "fs".into(),
            transport: "stdio".into(),
            ..Default::default()
        };
        assert!(stdio_no_cmd.validate().is_err());

        let stdio_with_url = UpstreamEntry {
            name: "fs".into(),
            transport: "stdio".into(),
            command: Some("npx".into()),
            url: Some("http://mcp:8080".into()),
            ..Default::default()
        };
        assert!(stdio_with_url.validate().is_err());

        // Unknown transport is rejected.
        let unknown = UpstreamEntry {
            name: "x".into(),
            transport: "websocket".into(),
            url: Some("http://mcp:8080".into()),
            ..Default::default()
        };
        assert!(unknown.validate().is_err());
    }

    #[test]
    fn test_upstream_gates() {
        let gates = UpstreamGates {
            enabled_transports: vec!["sse".into()],
            allow_dynamic_stdio: false,
            allowed_stdio_commands: vec!["npx".into(), "/usr/bin/node".into()],
            deny_private: false,
        };
        assert!(gates.transport_enabled("sse"));
        assert!(!gates.transport_enabled("streamable-http"));
        assert!(gates.command_allowed("npx"));
        assert!(gates.command_allowed("/usr/local/bin/npx"));
        assert!(gates.command_allowed("/usr/bin/node"));
        assert!(!gates.command_allowed("bash"));

        let open = UpstreamGates::default();
        assert!(open.transport_enabled("stdio"));
        assert!(open.command_allowed("anything"));
    }

    #[test]
    fn test_config_toml_deserialize() {
        let toml_str = r#"
            [proxy]
            listen = "tcp://0.0.0.0:9090"
            upstream_url = "http://mcp:8080"
            session_ttl_secs = 3600

            [security]
            engine_url = "http://engine:8082"
            fallback_policy = "default_deny"

            [security.fast_path]
            enabled = false

            [audit]
            backend = "kafka"
            kafka_brokers = "kafka:9092"

            [trace]
            enabled = false

            [memory]
            enabled = true
            max_entry_size = 8192
        "#;
        let cfg: ProxyConfig = toml::from_str(toml_str).unwrap();
        assert_eq!(cfg.proxy.listen, "tcp://0.0.0.0:9090");
        assert_eq!(cfg.proxy.upstream_url, "http://mcp:8080");
        assert_eq!(cfg.proxy.session_ttl_secs, 3600);
        assert_eq!(cfg.security.engine_url, "http://engine:8082");
        assert_eq!(cfg.security.fallback_policy, "default_deny");
        assert!(!cfg.security.fast_path.enabled);
        assert_eq!(cfg.audit.backend, "kafka");
        assert_eq!(cfg.audit.kafka_brokers, "kafka:9092");
        assert!(!cfg.trace.enabled);
        assert!(cfg.memory.enabled);
        assert_eq!(cfg.memory.max_entry_size, 8192);
    }

    fn admin(listen: &str) -> AdminSection {
        AdminSection {
            listen: listen.to_string(),
            token_file: String::new(),
        }
    }

    #[test]
    fn admin_loopback_only_accepts_loopback_binds() {
        for ok in [
            "",
            "127.0.0.1:19400",
            "localhost:19400",
            "[::1]:19400",
            "::1:19400",
            "tcp://127.0.0.1:19400",
        ] {
            assert!(
                admin(ok).validate_loopback_only().is_ok(),
                "loopback bind '{ok}' must be accepted"
            );
        }
    }

    #[test]
    fn admin_loopback_only_rejects_external_binds() {
        for bad in [
            "0.0.0.0:19400",
            "192.168.1.8:19400",
            "10.0.0.1:19400",
            "[::]:19400",
            ":19400",
            "tcp://0.0.0.0:19400",
        ] {
            let err = admin(bad)
                .validate_loopback_only()
                .err()
                .unwrap_or_default();
            assert!(
                err.contains("non-loopback") || err.contains("missing host"),
                "external bind '{bad}' must be rejected, got: {err}"
            );
        }
    }

    #[test]
    fn admin_loopback_only_fails_closed_on_unresolvable_host() {
        let err = admin("no-such-host.invalid:19400")
            .validate_loopback_only()
            .err()
            .unwrap_or_default();
        assert!(err.contains("cannot resolve"), "got: {err}");
    }

    #[test]
    fn admin_token_empty_path_is_ok_empty() {
        assert_eq!(admin("").read_token().unwrap(), "");
    }

    #[test]
    fn admin_token_rejects_empty_file() {
        let path = std::env::temp_dir().join(format!(
            "virbius-admin-empty-{}-{:x}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_millis()
        ));
        std::fs::write(&path, "   \n  ").unwrap();
        let sec = AdminSection {
            listen: "127.0.0.1:19400".into(),
            token_file: path.to_string_lossy().to_string(),
        };
        let err = sec.read_token().err().unwrap_or_default();
        std::fs::remove_file(&path).ok();
        assert!(err.contains("empty"), "got: {err}");
    }

    #[test]
    fn admin_token_reads_and_trims() {
        let path = std::env::temp_dir().join(format!(
            "virbius-admin-token-{}-{:x}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_millis()
        ));
        std::fs::write(&path, "  s3cr3t  \n").unwrap();
        let sec = AdminSection {
            listen: "127.0.0.1:19400".into(),
            token_file: path.to_string_lossy().to_string(),
        };
        let token = sec.read_token().unwrap();
        std::fs::remove_file(&path).ok();
        assert_eq!(token, "s3cr3t");
    }
}
