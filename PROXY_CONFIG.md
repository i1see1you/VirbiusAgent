# virbius-mcp-proxy Configuration Reference

[中文版](PROXY_CONFIG.zh.md)

`virbius-mcp-proxy` is an MCP security proxy positioned between the Agent client and upstream MCP Servers. It provides License verification, risk engine evaluation, audit logging, and decision chain tracing.

## Contents

- [Configuration File](#configuration-file)
- [Full Configuration Reference](#full-configuration-reference)
  - [proxy — Transport & Upstream](#proxy--transport--upstream)
  - [security — Security Configuration](#security--security-configuration)
  - [audit — Audit Configuration](#audit--audit-configuration)
  - [trace — Trace Configuration](#trace--trace-configuration)
  - [memory — Memory Interceptor](#memory--memory-interceptor)
- [Environment Variables](#environment-variables)
- [Dev Configuration Example (Kafka)](#dev-configuration-example-kafka)
- [Production Configuration Example (Kafka)](#production-configuration-example-kafka)
- [Backend Selection Logic](#backend-selection-logic)
- [License Credential Configuration](#license-credential-configuration)
- [Startup Modes](#startup-modes)
- [Command line](#command-line)
- [Common errors](#common-errors)

---

## Configuration File

The proxy searches for a configuration file in the following order and loads the first one found:

| Priority | Path | Description |
|----------|------|-------------|
| 1 | `./virbius-mcp-proxy.toml` | Current working directory |
| 2 | `/etc/virbius/mcp-proxy.toml` | System directory |

If neither file exists, all defaults are used with environment variable overrides.

> **`--config <path>` is explicit**: a file given via `--config` MUST be readable
> and parse — a typo'd path or malformed TOML exits(2) instead of silently
> falling back to defaults. Without it the search table applies; a search-path
> file that exists but fails to parse now prints a **warning** (it used to be
> completely silent). All configuration can still be overridden via environment
> variables.

---

## Full Configuration Reference

### proxy — Transport & Upstream

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `listen` | string | `"stdio"` | Listen address: `"stdio"` (stdin/stdout) or `"tcp://0.0.0.0:9090"` / `"http://0.0.0.0:9090"` |
| `upstream_url` | string | `"http://localhost:8080"` | Single upstream MCP Server URL (shorthand mode) |
| `upstream_sse_path` | string | `"/sse"` | Upstream SSE endpoint path |
| `upstreams` | array | `[]` | Multi-upstream mode config (mutually exclusive with `upstream_url`; `upstreams` takes priority) |
| `session_ttl_secs` | u64 | `1800` | Session TTL in seconds; cleaned up on expiry |
| `enabled_upstream_transports` | array | `[]` (all) | Transports allowed in this deployment: `auto`, `sse`, `streamable-http`, `stdio`. Entries using a disabled transport are rejected at startup when explicitly configured (static) and dropped when coming from the pushed policy; the implicit legacy `default` upstream is skipped with a warning instead of aborting, so policy-driven deployments can run gated to a transport subset |
| `allow_dynamic_stdio_upstreams` | bool | `false` | Allow Control-pushed policies to define stdio upstreams. Static TOML stdio entries are always allowed |
| `allowed_stdio_commands` | array | `[]` (unrestricted) | Defense-in-depth command allowlist for **dynamic** stdio entries (basename or absolute path) |
| `upstream_deny_private` | bool | `false` | Deny upstream URLs resolving to private/loopback addresses. Link-local and cloud-metadata addresses are always denied |

**Multi-upstream `upstreams` array elements:**

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `name` | string | — | Upstream name (used for routing and logging) |
| `transport` | string | `"auto"` | `auto` (probe Streamable HTTP, fall back to legacy SSE), `streamable-http`, `sse`, `stdio` |
| `url` | string | — | HTTP-family upstream URL (required for `auto` / `sse` / `streamable-http`; forbidden for `stdio`) |
| `http_path` | string | `"/mcp"` | Streamable HTTP endpoint path |
| `sse_path` | string | `"/sse"` | Legacy SSE endpoint path |
| `headers` | table | `{}` | Extra request headers (e.g. `Authorization`). **Static TOML only** — policy-pushed headers are rejected |
| `command` | string | — | stdio: executable to spawn (no shell; argv is passed literally) |
| `args` | array | `[]` | stdio: argv entries |
| `env` | table | `{}` | stdio: extra environment. The child receives only these plus `PATH`/`HOME`/`LANG`/`LC_ALL`/`TMPDIR` — proxy secrets are never inherited |
| `cwd` | string | — | stdio: working directory (must exist) |
| `timeout_ms` | u64 | `30000` | Per-upstream request timeout: header phase, non-streaming body read, request-scoped SSE and the 202 reply wait. Long-lived server→client GET streams are not capped by it; they reconnect after a 120s idle period. |

> If `upstreams` is empty and `upstream_url` is non-empty, it is auto-normalized into a single-entry `upstreams` array with `transport = "auto"`.

**Upstream transport semantics:**

| Transport | Session model | Notes |
|---|---|---|
| `stdio` | One child process per (session, upstream); `listen = "stdio"` yields a single child | No auto-restart: a crashed child fails in-flight requests and is respawned on next use |
| `streamable-http` | MCP 2025-06-18: `Mcp-Session-Id`, `MCP-Protocol-Version`, DELETE on close; 404 re-initializes once | Optional GET stream for server notifications (disabled automatically on 404/405) |
| `sse` | Legacy HTTP+SSE (2024-11-05) | Kept for compatibility |
| `auto` | Probes Streamable HTTP first, falls back to legacy SSE only on 404/405/non-JSON | Detection is cached per resolved entry |

**Isolation semantics:** HTTP-family upstreams share one upstream session per
(tenant, upstream) across downstream sessions (same as previous releases);
stdio upstreams are one child per downstream session. Do not describe the
proxy as "per-session isolated" for HTTP upstreams — server-side session state
is shared across clients of the same tenant.

---

### security — Security Configuration

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `control_base_url` | string | `"http://localhost:8080"` | Control Plane URL — used by `enroll` as the default target and derived from `VIRBIUS_BASE_URL` |
| `engine_url` | string | `"http://localhost:8082"` | Risk engine URL |
| `license_public_key` | string | `""` | Path to License public key PEM file (Ed25519) |
| `license_file` | string | `""` | Path to License JWT file (fallback credential) |
| `fallback_policy` | string | `"minimum_privilege"` | Fallback policy when no License is present |

**`fallback_policy` options:**

| Value | Behavior |
|-------|----------|
| `"minimum_privilege"` | Allow low-risk tools, deny high-risk tools |
| `"default_deny"` | Deny all |
| `"audit_only"` | Allow all (audit-only logging) |

**`[security.fast_path]` — Fast Path:**

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `enabled` | bool | `true` | Enable fast path (skip Engine evaluation) |
| `warmup_calls` | u32 | `5` | Warmup calls — first N calls always go through the Engine |
| `risk_threshold` | u32 | `30` | Risk score threshold — calls below this use fast path |

**`[security.failover]` — Engine Failover:**

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `high_risk_fail_closed` | bool | `true` | Deny high-risk tools when Engine is unavailable (takes precedence over `low_risk_fail_open`) |
| `low_risk_fail_open` | bool | `false` | Allow low-risk tools when Engine is unavailable and `sandbox_type == "none"` |
| `engine_timeout_ms` | u64 | `10000` | Engine call timeout in milliseconds |

**`[security.output_review]` — Tool Output Safety Review:**

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `enabled` | bool | `true` | Enable LLM-based output content review (`role=output`). Disabling this does **not** disable STI |
| `min_text_length` | usize | `128` | Minimum text length (characters) to trigger review |
| `min_risk_score` | u32 | `50` | Minimum session risk score to trigger review |
| `fail_open` | bool | `true` | Allow output when Engine is unavailable (false = block) |

**`[security.sti]` — STI Indirect-Injection Check on Tool Returns (independent of `output_review`):**

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `enabled` | bool | `true` | Enable STI checks via Engine `/v1/evaluate/tool-result` |
| `min_text_length` | usize | `128` | Minimum text length (characters) for non-external tools to trigger STI |
| `min_risk_score` | u32 | `50` | Minimum session risk score to trigger STI regardless of length |
| `external_tools_exempt` | bool | `true` | External data tools bypass length/risk thresholds (any non-blank return is checked) |
| `external_tools` | string[] | `[]` | Extra external tool names merged with the built-in 30 (case-insensitive, namespace prefix after last `__` or `/` stripped). Keep aligned with engine `VIRBIUS_TAINT_EXTERNAL_TOOLS` for sub-128-char returns |
| `fail_open` | bool | `true` | Allow tool result when STI endpoint fails (false = replace with block message) |

> Control-pushed tenant policy snapshots (if present in Redis for the tenant) override the corresponding local `output_review` / `sti` sections. Snapshots published by older Control versions without `sti` default `sti` to enabled with external-tool exemption.

---

### audit — Audit Configuration

Records audit events for each tool call decision (allow / block / challenge).

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `backend` | string | `""` | Backend type: `"kafka"` (empty auto-selects Kafka when brokers are set, else Disabled) |
| `redis_url` | string | `""` | Shared Redis address (`host:port`). The audit bus is Kafka-only; this now only backs the policy-subscription / delegated-snapshot default |
| `kafka_brokers` | string | `""` | Comma-separated Kafka broker list |
| `kafka_topic` | string | `"virbius-audit-events"` | Kafka topic name |
| `sample_rate` | f64 | `1.0` | Sampling rate `0.0`–`1.0` (only applies to `allow` events) |
| `wal_dir` | string | `""` | Local JSONL audit WAL directory. Empty disables WAL; requires the Kafka audit backend |
| `wal_max_bytes` | u64 | `1073741824` | Total WAL capacity before backpressure |
| `wal_retention_secs` | u64 | `86400` | Retention for processed, closed WAL segments before reclaim |

When `wal_dir` is set, every audit event is appended to a local JSONL WAL before Kafka delivery. The Kafka sampling decision is persisted with the record, so sampled-out allows remain in the local WAL while blocks/denies are always delivered. WAL data is synced with a 5-second group commit; process crashes can recover written records, while power loss can lose up to the last 5 seconds of unsynced events. WAL capacity exhaustion applies backpressure instead of silently dropping events; mount `wal_dir` on a persistent volume for restart durability.

---

### trace — Trace Configuration

Decision chain tracing records the full tool call chain: input → reasoning → tool_call → tool_result → output.

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `backend` | string | `""` | Backend type: `"kafka"` (empty auto-selects Kafka when brokers are set, else Disabled) |
| `kafka_brokers` | string | `""` | Kafka broker list |
| `kafka_topic` | string | `"virbius-trace-events"` | Kafka topic name |
| `enabled` | bool | `true` | Enable/disable tracing |

---

### memory — Memory Interceptor

The memory interceptor overrides the edge manifest's memory configuration at the proxy level. It detects injection risks when an Agent writes to memory via tools.

| Field | Type | Default | Description |
|-------|------|---------|-------------|
| `enabled` | bool | `false` | Enable memory interception |
| `max_entry_size` | usize | `4096` | Maximum bytes per memory entry |
| `tool_patterns` | array | `[]` | Tool name match patterns that trigger memory interception |

---

## Environment Variables

All configuration can be overridden via environment variables, **with higher priority than the config file**.

### Transport & Upstream

| Environment Variable | Maps To |
|---------------------|---------|
| `VIRBIUS_TRANSPORT` | `proxy.listen` |
| `VIRBIUS_UPSTREAM_URL` | `proxy.upstream_url` |
| `VIRBIUS_UPSTREAM_SSE_PATH` | `proxy.upstream_sse_path` |
| `VIRBIUS_UPSTREAMS` | `proxy.upstreams` (JSON array format) |
| `VIRBIUS_ENABLED_UPSTREAM_TRANSPORTS` | `proxy.enabled_upstream_transports` (comma list) |
| `VIRBIUS_ALLOW_DYNAMIC_STDIO_UPSTREAMS` | `proxy.allow_dynamic_stdio_upstreams` |
| `VIRBIUS_ALLOWED_STDIO_COMMANDS` | `proxy.allowed_stdio_commands` (comma list) |
| `VIRBIUS_UPSTREAM_DENY_PRIVATE` | `proxy.upstream_deny_private` |
| `VIRBIUS_SESSION_TTL_SECS` | `proxy.session_ttl_secs` |

`VIRBIUS_UPSTREAMS` example:
```bash
export VIRBIUS_UPSTREAMS='[{"name":"fs","url":"http://localhost:8001","sse_path":"/sse"},{"name":"gh","url":"http://localhost:8002","sse_path":"/sse"}]'
```

### Security

| Environment Variable | Maps To |
|---------------------|---------|
| `VIRBIUS_CONTROL_URL` | `security.control_base_url` |
| `VIRBIUS_ENGINE_URL` | `security.engine_url` |
| `VIRBIUS_LICENSE_PUBLIC_KEY` | `security.license_public_key` |
| `VIRBIUS_LICENSE_FILE` | `security.license_file` |
| `VIRBIUS_FALLBACK_POLICY` | `security.fallback_policy` |
| `VIRBIUS_OUTPUT_REVIEW_MIN_TEXT_LENGTH` | `security.output_review.min_text_length` (default `128` characters; only gates `review_output`, not STI) |
| `VIRBIUS_STI_ENABLED` | `security.sti.enabled` (`true`/`1` or `false`/`0`) |
| `VIRBIUS_STI_MIN_TEXT_LENGTH` | `security.sti.min_text_length` (default `128` characters, non-external tools) |
| `VIRBIUS_STI_MIN_RISK_SCORE` | `security.sti.min_risk_score` (default `50`) |
| `VIRBIUS_STI_EXTERNAL_TOOLS_EXEMPT` | `security.sti.external_tools_exempt` (`true`/`1` or `false`/`0`) |
| `VIRBIUS_STI_EXTERNAL_TOOLS` | `security.sti.external_tools` (comma-separated extra external tool names, merged with built-in defaults) |
| `VIRBIUS_STI_FAIL_OPEN` | `security.sti.fail_open` (`true`/`1` or `false`/`0`) |
| `VIRBIUS_AUTH_CONTROL_URL` | `auth.control_base_url` (evaluate-token exchange). When unset, a config-file value wins, then `VIRBIUS_CONTROL_URL` is used as the fallback — the engine rejects a bare `/v1/evaluate`, so an empty auth URL used to mean no token and a fail-open. |

#### Single base URL (opt-in)

| Environment Variable | Maps To |
|---------------------|---------|
| `VIRBIUS_BASE_URL` | Derives three endpoints from one value: `control_base_url` and `auth.control_base_url` become the base itself, `engine_url` becomes the same host on `:8082`. Only values still at their built-in defaults are replaced — explicit variables above or config-file values always win, and since `VIRBIUS_CONTROL_URL` also feeds `auth.control_base_url`, setting both keeps auth on `VIRBIUS_CONTROL_URL`. Cuts the env-var count to one for single-host deployments. |

### Audit

| Environment Variable | Maps To |
|---------------------|---------|
| `VIRBIUS_REDIS_URL` | `audit.redis_url` |
| `VIRBIUS_AUDIT_BACKEND` | `audit.backend` |
| `VIRBIUS_AUDIT_KAFKA_BROKERS` | `audit.kafka_brokers` |
| `VIRBIUS_AUDIT_KAFKA_TOPIC` | `audit.kafka_topic` |
| `VIRBIUS_AUDIT_WAL_DIR` | `audit.wal_dir` |
| `VIRBIUS_AUDIT_WAL_MAX_BYTES` | `audit.wal_max_bytes` |
| `VIRBIUS_AUDIT_WAL_RETENTION_SECS` | `audit.wal_retention_secs` |

#### Kafka SASL (P0)

The audit/trace Kafka producers honor these environment variables
(applied to both backends, read at producer creation):

| Variable | Default | Notes |
|---|---|---|
| `VIRBIUS_KAFKA_SECURITY_PROTOCOL` | *(empty = PLAINTEXT)* | `SASL_PLAINTEXT` or `SASL_SSL` (anything else aborts) |
| `VIRBIUS_KAFKA_SASL_MECHANISM` | `SCRAM-SHA-256` | |
| `VIRBIUS_KAFKA_SASL_USERNAME` / `VIRBIUS_KAFKA_SASL_PASSWORD` | *(empty)* | required for SASL modes |
| `VIRBIUS_KAFKA_SSL_CA` | *(empty)* | CA bundle path, only used with `SASL_SSL` |

Redis URLs with an embedded password are accepted wherever the proxy reads a
Redis URL (policy subscription, delegated snapshot): `redis://:<password>@host:port`.

### Trace

| Environment Variable | Maps To |
|---------------------|---------|
| `VIRBIUS_TRACE_BACKEND` | `trace.backend` |
| `VIRBIUS_TRACE_KAFKA_BROKERS` | `trace.kafka_brokers` |
| `VIRBIUS_TRACE_KAFKA_TOPIC` | `trace.kafka_topic` |

---

## Dev Configuration Example (Kafka)

Development environments use Kafka as the audit and tracing backend too (Compose-provided broker, `localhost:9092`):

**`virbius-mcp-proxy.toml`:**

```toml
[proxy]
listen = "stdio"
upstream_url = "http://localhost:8080"
session_ttl_secs = 1800

[security]
engine_url = "http://localhost:8082"
license_public_key = "/path/to/license_pub.pem"
license_file = "/path/to/agent-license.jwt"
fallback_policy = "minimum_privilege"

[security.fast_path]
enabled = true
warmup_calls = 5
risk_threshold = 30

[security.failover]
high_risk_fail_closed = true
low_risk_fail_open = false
engine_timeout_ms = 10000

[security.output_review]
enabled = true
min_text_length = 128
min_risk_score = 50
fail_open = true

[security.sti]
enabled = true
min_text_length = 128
min_risk_score = 50
external_tools_exempt = true
external_tools = []
fail_open = true

# Audit — Kafka
[audit]
backend = "kafka"
kafka_brokers = "localhost:9092"
kafka_topic = "virbius-audit-events"
sample_rate = 1.0

# Trace — Kafka
[trace]
backend = "kafka"
kafka_brokers = "localhost:9092"
kafka_topic = "virbius-trace-events"
enabled = true
```

Or using environment variables (no config file needed):

```bash
export VIRBIUS_TRANSPORT=stdio
export VIRBIUS_UPSTREAM_URL=http://localhost:8080
export VIRBIUS_ENGINE_URL=http://localhost:8082
export VIRBIUS_LICENSE_PUBLIC_KEY=/path/to/license_pub.pem
export VIRBIUS_LICENSE_FILE=/path/to/agent-license.jwt
export VIRBIUS_REDIS_URL=localhost:6379
export VIRBIUS_AUDIT_BACKEND=kafka
export VIRBIUS_AUDIT_KAFKA_BROKERS=localhost:9092
export VIRBIUS_TRACE_BACKEND=kafka
export VIRBIUS_TRACE_KAFKA_BROKERS=localhost:9092

cargo run --release -p virbius-mcp-proxy
```

**Verifying the Kafka topics:**

```bash
# View audit events
kafka-console-consumer.sh --bootstrap-server localhost:9092 \
  --topic virbius-audit-events --from-beginning --max-messages 10

# View trace events
kafka-console-consumer.sh --bootstrap-server localhost:9092 \
  --topic virbius-trace-events --from-beginning --max-messages 10
```

---

## Production Configuration Example (Kafka)

Production environments use Kafka as the audit and tracing backend:

**`/etc/virbius/mcp-proxy.toml`:**

```toml
[proxy]
listen = "tcp://0.0.0.0:9090"

# Multi-upstream mode
[[proxy.upstreams]]
name = "filesystem"
url = "http://mcp-server-1:8001"
sse_path = "/sse"

[[proxy.upstreams]]
name = "github"
url = "http://mcp-server-2:8002"
sse_path = "/sse"

session_ttl_secs = 1800

[security]
control_base_url = "http://virbius-control:8080"
engine_url = "http://virbius-engine:8082"
license_public_key = "/etc/virbius/license_pub.pem"
license_file = "/etc/virbius/agent-license.jwt"
fallback_policy = "minimum_privilege"

[security.fast_path]
enabled = true
warmup_calls = 5
risk_threshold = 30

[security.failover]
high_risk_fail_closed = true
low_risk_fail_open = false
engine_timeout_ms = 10000

[security.output_review]
enabled = true
min_text_length = 128
min_risk_score = 50
fail_open = true

[security.sti]
enabled = true
min_text_length = 128
min_risk_score = 50
external_tools_exempt = true
external_tools = []
fail_open = true

# Audit — Kafka
[audit]
backend = "kafka"
kafka_brokers = "kafka-1:9092,kafka-2:9092,kafka-3:9092"
kafka_topic = "virbius-audit-events"
sample_rate = 0.1

# Trace — Kafka
[trace]
backend = "kafka"
kafka_brokers = "kafka-1:9092,kafka-2:9092,kafka-3:9092"
kafka_topic = "virbius-trace-events"
enabled = true
```

Or using environment variables:

```bash
export VIRBIUS_TRANSPORT=tcp://0.0.0.0:9090
export VIRBIUS_ENGINE_URL=http://virbius-engine:8082
export VIRBIUS_LICENSE_PUBLIC_KEY=/etc/virbius/license_pub.pem
export VIRBIUS_LICENSE_FILE=/etc/virbius/agent-license.jwt
export VIRBIUS_AUDIT_BACKEND=kafka
export VIRBIUS_AUDIT_KAFKA_BROKERS=kafka-1:9092,kafka-2:9092,kafka-3:9092
export VIRBIUS_AUDIT_KAFKA_TOPIC=virbius-audit-events
export VIRBIUS_TRACE_BACKEND=kafka
export VIRBIUS_TRACE_KAFKA_BROKERS=kafka-1:9092,kafka-2:9092,kafka-3:9092
export VIRBIUS_TRACE_KAFKA_TOPIC=virbius-trace-events

virbius-mcp-proxy
```

**Verifying Kafka topics:**

```bash
# Consume audit events
kafka-console-consumer.sh --bootstrap-server kafka-1:9092 \
  --topic virbius-audit-events --from-beginning --max-messages 10

# Consume trace events
kafka-console-consumer.sh --bootstrap-server kafka-1:9092 \
  --topic virbius-trace-events --from-beginning --max-messages 10
```

---

## Backend Selection Logic

Audit and tracing backends follow the same selection logic (Kafka-only):

```
backend == "kafka" and kafka_brokers is non-empty
    → Kafka

otherwise
    → Disabled (no events sent)
```

| Item | Value |
|---|---|
| **Environment** | dev / staging / prod (Kafka everywhere) |
| **Topic** | `virbius-audit-events` / `virbius-trace-events` |
| **Authentication** | Determined by broker config (SASL/SSL, see Kafka SASL above) |
| **Message Key** | `tenant_id` (for partition routing) |
| **Fault Tolerance** | `message.timeout.ms=5000`, auto-reconnect; with `audit.wal_dir`, WAL buffering/replay with broker `acks=all` and idempotent producer |
| **Queue Buffer** | 512 (audit, in-memory when WAL disabled) / 1024 (trace) |
| **Audit WAL** | Local JSONL segments; 5s group commit; processed checkpoint; sampled-out allows retained locally |

> The Redis Stream backend has been removed; `audit.redis_url` is retained only as the shared default endpoint for the policy subscription / delegated snapshot.

---

## License Credential Configuration

### Public Key (for signature verification)

Obtain the public key PEM from the VirbiusAgent console (Agent Credentials → Signing Keys), then save it to a file:

```bash
# After copying the public key from the console
cat > /etc/virbius/license_pub.pem << 'EOF'
-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEA...
-----END PUBLIC KEY-----
EOF
```

### License JWT (Fallback Credential)

After issuing a credential in the console, save the JWT string to a file (single line):

```bash
# Copy the JWT after issuance and save to a file
echo 'eyJhbGciOiJFZERTQSIsInR5cCI6IkpXVCJ9.eyJhcHBfaWQiOi...' > /etc/virbius/agent-license.jwt
```

### Priority

License JWT has two sources, in priority order:

1. **Agent-provided** (`initialize._meta.license_jwt`) — The Agent carries it in the MCP `initialize` request
2. **Config file fallback** (`license_file`) — Used when the Agent does not provide one

If both sources are empty, the `fallback_policy` is applied.

> JWT default validity is 1 year (31536000 seconds), customizable at issuance. After expiry, re-issue and update the file.

---

## Startup Modes

### stdio Mode (Sidecar)

```bash
# Method 1: Use config file (current directory)
cd /opt/virbius && virbius-mcp-proxy

# Method 2: Use environment variables
VIRBIUS_TRANSPORT=stdio VIRBIUS_UPSTREAM_URL=http://localhost:8080 virbius-mcp-proxy
```

Agent client configuration (using Claude Desktop as example):

```json
{
  "mcp_servers": {
    "virbius_proxied": {
      "command": "/opt/virbius/virbius-mcp-proxy",
      "args": [],
      "env": {
        "VIRBIUS_UPSTREAM_URL": "http://localhost:8080",
        "VIRBIUS_ENGINE_URL": "http://localhost:8082",
        "VIRBIUS_LICENSE_PUBLIC_KEY": "/etc/virbius/license_pub.pem",
        "VIRBIUS_LICENSE_FILE": "/etc/virbius/agent-license.jwt",
        "VIRBIUS_REDIS_URL": "localhost:6379"
      }
    }
  }
}
```

### SSE/HTTP Mode (Remote)

```bash
# Method 1: Use config file
virbius-mcp-proxy  # config file has listen = "tcp://0.0.0.0:9090"

# Method 2: Use environment variables
VIRBIUS_TRANSPORT=tcp://0.0.0.0:9090 virbius-mcp-proxy
```

Agent client connection:

```
SSE endpoint:   http://proxy-host:9090/sse
Message endpoint: http://proxy-host:9090/messages/?session_id=xxx
Simple HTTP:    POST http://proxy-host:9090/
```

### Docker

```bash
docker run -d \
  --name virbius-mcp-proxy \
  -p 9090:9090 \
  -v /etc/virbius/mcp-proxy.toml:/etc/virbius/mcp-proxy.toml:ro \
  -v /etc/virbius/license_pub.pem:/etc/virbius/license_pub.pem:ro \
  -v /etc/virbius/agent-license.jwt:/etc/virbius/agent-license.jwt:ro \
  virbius/mcp-proxy:latest
```

---

## Command line

```
virbius-mcp-proxy [--config <path>] [run]      # run (default)
virbius-mcp-proxy doctor [--config <path>]     # pre-flight self-check
virbius-mcp-proxy enroll [options]             # fetch license + public key from control
virbius-mcp-proxy --help / --version
```

### doctor — pre-flight self-check

One command answers "why won't this connect": config summary, public-key parse
check, license verification (with days remaining) and connectivity probes for
engine / control / token-exchange / upstreams. Connectivity problems are
**WARN**-only (the proxy fail-overs); config/license problems are **FAIL**
(exit code 1).

```bash
VIRBIUS_LICENSE_FILE=/etc/virbius/agent-license.jwt \
VIRBIUS_LICENSE_PUBLIC_KEY=/etc/virbius/license_pub.pem \
VIRBIUS_BASE_URL=http://virbius-control:8080 \
virbius-mcp-proxy doctor
```

### enroll — one-command credential fetch

Turns "hand-assemble license.jwt + license_pub.pem" into one command: ensure the
tenant (idempotent) → register tools → issue the license → fetch the public key
→ write both files.

```bash
virbius-mcp-proxy enroll \
  --control http://127.0.0.1:8080 \
  --tenant my-tenant --app-id my-agent \
  --tools read_file,search \
  --out-dir /etc/virbius
```

Security posture:

- The admin credential is read **only** from the `VIRBIUS_ADMIN_API_KEY` env var
  (sent as `X-Virbius-Api-Key`). There is deliberately no CLI flag — flags leak
  through shell history and `ps`.
- Both files are written mode **0600**; the PEM is normalised to exactly one
  trailing newline.
- The **JWT itself is never printed** — only app_id / tenant / tool window /
  validity and the file paths.
- Re-enrolling an app that already has an active license returns 409; pass
  `--revoke` to revoke the old license and reissue.

### GET /status — runtime operator surface (tcp/http mode)

`GET http://<proxy>:9090/status` returns: version, uptime, upstream/engine/
control wiring, audit/trace backends, the **fallback license summary and
verification result**, and the last 50 decisions (including allows the audit
sampling dropped). Read-only; never exposes key material. Check here first when
asking "what did the proxy just decide and why" — no Kafka grepping required.

---

## Common errors

| Error | Meaning | Check |
|-------|---------|-------|
| `license app_id mismatch: jwt='…', session='…'` | The license's app_id differs from the session's | Does `_meta.app_id` match the `--app-id` used at issuance? |
| `license public key PEM unparseable: …` | The public-key file failed to parse (a trailing blank line is now auto-trimmed, so a failure means the content is not an Ed25519 PEM) | Validate with `doctor`; re-download from control or write it via `enroll` |
| `license signature invalid` | Ed25519 verification failed | Key does not pair with the issuer (stale PEM after rotate-key); refetch the public key |
| `license expired` | The license has expired | Reissue in the console, then `enroll --revoke` |
| `-32001 license_invalid` | Any of the license failures above | Read the specific reason text |
| `-32004 not_in_allowlist` | Tool is not in the license allowlist | Add the tool to allowed_tools and reissue, or restrict the agent to allowlisted tools |
| engine 401 `missing_token` | The engine requires an evaluate token but the proxy has no exchange endpoint configured | Set `VIRBIUS_AUTH_CONTROL_URL`, or let `VIRBIUS_BASE_URL` derive it; `VIRBIUS_CONTROL_URL` is used as the last fallback |
| `-32603 Upstream MCP server error (…)` | The upstream MCP server is unreachable/failed | See the upstream probe in `doctor`; check upstream_url / sse_path |

### stdio mode (no HTTP surface)

Most MCP clients (Claude Desktop, etc.) spawn the proxy as a stdio sidecar. There
is no HTTP port there, so the operator surface rides the same JSON-RPC wire: send

```json
{"jsonrpc":"2.0","id":1,"method":"virbius/status"}
```

and get back `{version, sessions_active, fallback_license{app_id,tenant_id,allowed_tools,verified}, recent_decisions[]}`
— the stdio equivalent of `GET /status` (it is a local method; never forwarded
upstream). `doctor` works identically in stdio mode (it is a CLI self-check).

### Error shape & surfacing denials to the LLM

Every Virbius failure is a JSON-RPC error whose `message` (and `data.reason`) is a
**human sentence**; the stable machine token lives in `data.reason_code` (and the
numeric `error.code`). `rule_id` is internal and never surfaced.

```jsonc
"error": {
  "code": -32004,
  "message": "The tool call was blocked by policy: tool 'danger_exec' not in license allowlist.",
  "data": {
    "reason_code": "not_in_allowlist",
    "reason": "The tool call was blocked by policy: tool 'danger_exec' not in license allowlist.",
    "tool_name": "danger_exec", "trace_id": "…", "session_risk_score": 0, "http_analog": 403
  }
}
```

Standard JSON-RPC errors (`-32603` upstream/transport, parse errors) keep a short
fixed message — they never embed raw upstream error text.

The OpenAI Agents SDK's **default** `failure_error_function` replaces the message
with a generic "An error occurred … try again", hiding the reason. Pass a
pass-through formatter to reveal the proxy's message verbatim (no detection, no
rewriting):

```python
from virbius_mcp_python import virbius_tool_error
MCPServerSse({"url": proxy_sse_url}, failure_error_function=virbius_tool_error)
```

In-process SDK mode (`govern` / `VirbiusGuard.openai_tool`) reveals it
automatically and type-safely: a denial raises `VirbiusDenied` (a `PermissionError`
subclass that carries `reason_code` and the structured `decision`), which is
surfaced; any other exception keeps the generic line so a user tool's internal
error text never reaches the model.

The wording itself is single-sourced in `virbius_mcp_python.policy_blocked_message(reason)`
(used by `VirbiusGuard.guard()`), and the choice to surface a human sentence
rather than the SDK default is A/B-validated: on the same agent at temperature 0,
the SDK's "Please try again." nudge made the model retry a policy refusal, while
the Virbius wording did not. Reproduce with `scripts/test-error-wording-ab.sh`
(informational; SKIPs without a key).
