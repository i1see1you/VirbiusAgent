#!/usr/bin/env bash
# =============================================================================
# Agent kill-switch E2E (control -> Redis -> engine + MCP proxy).
#
# Hermetic: boots a private control + engine + real proxy on unique high ports,
# a private temp data dir, Redis logical DB 1, and unique Kafka topics/consumer
# groups. Existing user services on :8080/:18080/:8082 are never touched.
#
# Everything data-related goes through the Virbius ops-console/control HTTP API
# exactly as an operator would:
#   - tenants / tools / license issued via /api/v1/admin/tenants/...
#   - API keys bootstrapped via /api/v1/admin/platform/api-credentials then
#     tenant credential endpoints (stage-1 control with auth disabled creates
#     the first platform key; stage-2 restarts the SAME data dir with API-key
#     auth + pepper enabled, proving legacy SHA-256 keys auto-upgrade)
#   - kill/release/list via /api/v1/admin/tenants/{t}/agents/{app}/kill|release
#     and /agent-kills
#   - audit verified via /audit/decision-bom/{traceId} and /audit/recent
# The script NEVER opens the control SQLite file, NEVER runs redis-cli, and
# never writes Redis directly. Kafka topic creation is infra setup only.
#
# Coverage:
#   * permission matrix: viewer read-only; tenant_admin own tenant only;
#     platform_admin allowed; License JWT / evaluate token / missing / bogus
#     API key -> 401; viewer POST -> 403; cross-tenant -> 403
#   * validation: blank tenant/app, missing/blank/short/long reason -> 400
#   * kill/release idempotency, version bump, stop_id stable, already_* actions,
#     release of never-killed app (version 0, stop_id null)
#   * real proxy: warmed-up fast-path session is blocked with -32022 /
#     reason_code=agent_killed / http_analog=423 BEFORE allowlist/fast-path;
#     spoofed _meta.tenant_id cannot dodge the block; release restores the SAME
#     session with the SAME fallback License (no re-issue)
#   * real engine auth: direct evaluate -> 423 AGENT_KILLED + stop_id (also on
#     a tenant-mismatch body, because the kill check precedes mismatch), then
#     release restores 200 and tenant mismatch returns 403 subject_mismatch
#   * proxy with local kill switch disabled: engine 423 is mapped to -32022
#     deterministically (no retry / no fail-open) and restored after release
#   * audit: kill/release control events (scene=agent_kill, layer=control,
#     operator attribution) and proxy blocked events (layer=edge,
#     reason_code=AGENT_KILLED) ingested despite audit sample_rate=0.0
#   * proxy /status: kill_switch enabled/initialised/active_states,
#     fallback_license verified, recent_decisions include the block
#
# Usage:        bash scripts/test-agent-kill-switch-e2e.sh
# Skip builds:  SKIP_BUILD=1 bash scripts/test-agent-kill-switch-e2e.sh
# Keep logs:    KEEP_WORK=1  bash scripts/test-agent-kill-switch-e2e.sh
# =============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# shellcheck source=scripts/lib/openssl.sh
source "$ROOT/scripts/lib/openssl.sh"
virbius_openssl_select || exit 1
cd "$ROOT"

# Unique high ports; all preflighted, never killed.
CONTROL_PORT="${CONTROL_PORT:-18185}"
ENGINE_PORT="${ENGINE_PORT:-18187}"
MOCK_PORT="${MOCK_PORT:-18188}"
UPSTREAM_PORT="${UPSTREAM_PORT:-19196}"
PROXY_PORT="${PROXY_PORT:-19195}"
PROXY_ADMIN_PORT="${PROXY_ADMIN_PORT:-19295}"
PROXY2_PORT="${PROXY2_PORT:-19197}"
PROXY2_ADMIN_PORT="${PROXY2_ADMIN_PORT:-19296}"

REDIS_HOST="${REDIS_HOST:-127.0.0.1}"
REDIS_PORT="${REDIS_PORT:-6379}"
REDIS_URL="redis://$REDIS_HOST:$REDIS_PORT/1"

KAFKA_HOST="${KAFKA_HOST:-127.0.0.1}"
KAFKA_PORT="${KAFKA_PORT:-9092}"

RUN_ID="$(date +%s)$$"
TENANT="killsw-$RUN_ID"
TENANT2="killsw2-$RUN_ID"
APP_ID="ks-app-$RUN_ID"
APP2="ks-app2-$RUN_ID"
APP_NEVER="ks-never-$RUN_ID"
APP_PLATFORM="ks-plat-$RUN_ID"

AUDIT_TOPIC="virbius-audit-events-ks-$RUN_ID"
TRACE_TOPIC="virbius-trace-events-ks-$RUN_ID"
AUDIT_GROUP="ks-audit-$RUN_ID"
TRACE_GROUP="ks-trace-$RUN_ID"

ADMIN_LABEL="ks-tenant-admin-$RUN_ID"
VIEWER_LABEL="ks-tenant-viewer-$RUN_ID"
PLATFORM_LABEL="ks-platform-$RUN_ID"

ALLOW_TOOL="read_doc"
SLOW_TOOL="slow_doc"
BLOCK_TOOL="danger_exec"

SID_PRIMARY="ks-sid-primary-$RUN_ID"
SID_SPOOF="ks-sid-spoof-$RUN_ID"
SID_SECONDARY="ks-sid-secondary-$RUN_ID"
DIRECT_SID="ks-direct-sid-$RUN_ID"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/virbius-killswitch.XXXXXX")"
LOGS="$WORK/logs"
CONTROL_DATA="$WORK/control-data"
ENGINE_DATA="$WORK/engine-data"
mkdir -p "$LOGS" "$CONTROL_DATA" "$ENGINE_DATA" "$LOGS/control-logs" "$LOGS/engine-logs"

PASS=0
FAIL=0
green(){ printf '\033[0;32m%s\033[0m\n' "$*"; }
red(){ printf '\033[0;31m%s\033[0m\n' "$*"; }
info(){ printf '\033[0;36m[INFO]\033[0m %s\n' "$*"; }
check(){ if [ "$1" = "1" ]; then PASS=$((PASS+1)); green "  PASS  $2"; else FAIL=$((FAIL+1)); red "  FAIL  $2"; fi; }
jget(){ python3 -c "import sys,json;d=json.load(sys.stdin);$1" "${2:-}" 2>/dev/null || echo "PARSE_ERROR"; }
jf(){ local f="$1" expr="$2"; python3 -c "import sys,json;d=json.load(open(sys.argv[1]));$expr" "$f" 2>/dev/null || echo "PARSE_ERROR"; }

wait_http(){ # $1=url $2=tries
  local url="$1" tries="${2:-40}"
  for _ in $(seq 1 "$tries"); do
    curl -sf --max-time 2 "$url" >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}
assert_alive(){ # $1=pid $2=what
  if ! kill -0 "$1" 2>/dev/null; then
    red "$2 exited right after startup — log tail:"
    return 1
  fi
  return 0
}

cleanup() {
  info "shutting down this run's processes..."
  for pid in "${PROXY2_PID:-}" "${PROXY_PID:-}" "${CONTROL_PID:-}" "${ENGINE_PID:-}" "${UPSTREAM_PID:-}" "${MOCK_PID:-}"; do
    [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
  done
  wait 2>/dev/null || true
  if [ "${KEEP_WORK:-0}" = "1" ]; then
    info "KEEP_WORK=1: work dir at $WORK"
  else
    rm -rf "$WORK"
  fi
}
trap cleanup EXIT INT TERM

for bin in java cargo mvn curl python3 nc docker lsof; do
  command -v "$bin" >/dev/null 2>&1 || { red "missing required tool: $bin"; exit 2; }
done

# Our ports must be free. Fail rather than kill an unrelated listener.
for port in "$CONTROL_PORT" "$ENGINE_PORT" "$MOCK_PORT" "$UPSTREAM_PORT" \
            "$PROXY_PORT" "$PROXY_ADMIN_PORT" "$PROXY2_PORT" "$PROXY2_ADMIN_PORT"; do
  if lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1; then
    red "port $port is already in use; choose another via env (not killing it)"
    exit 2
  fi
done

nc -z "$REDIS_HOST" "$REDIS_PORT" 2>/dev/null || { red "Redis not reachable at $REDIS_HOST:$REDIS_PORT"; exit 2; }

if ! nc -z "$KAFKA_HOST" "$KAFKA_PORT" 2>/dev/null; then
  info "Kafka not on $KAFKA_HOST:$KAFKA_PORT — starting via docker-compose.infra.yml..."
  docker compose -p virbius-infra -f "$ROOT/docker-compose.infra.yml" up -d --wait kafka >/dev/null 2>&1 || true
  for _ in $(seq 1 30); do nc -z "$KAFKA_HOST" "$KAFKA_PORT" 2>/dev/null && break; sleep 1; done
  nc -z "$KAFKA_HOST" "$KAFKA_PORT" 2>/dev/null || { red "Kafka not reachable"; exit 2; }
fi
KAFKA_CID="$(docker ps --format '{{.Names}}' | grep -m1 kafka || true)"
[ -n "$KAFKA_CID" ] || { red "no kafka container found"; exit 2; }
for topic in "$AUDIT_TOPIC" "$TRACE_TOPIC"; do
  docker exec "$KAFKA_CID" /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 \
    --create --if-not-exists --topic "$topic" --partitions 3 --replication-factor 1 >/dev/null 2>&1 || true
done

APP_VER="$(grep -m1 '<version>' "$ROOT/pom.xml" | sed 's/.*<version>\(.*\)<\/version>.*/\1/')"
CONTROL_JAR="$ROOT/virbius-control/target/virbius-control-${APP_VER}.jar"
ENGINE_JAR="$ROOT/virbius-engine/target/virbius-engine-${APP_VER}.jar"
PROXY_BIN="$ROOT/target/debug/virbius-mcp-proxy"
if [ "${SKIP_BUILD:-0}" != "1" ] || [ ! -f "$CONTROL_JAR" ] || [ ! -f "$ENGINE_JAR" ]; then
  info "building control + engine (skip tests)..."
  mvn -q -pl virbius-engine,virbius-control -am package -DskipTests -Dskip.installnodenpm -Dskip.npm \
    > "$LOGS/build.log" 2>&1 || { red "maven build failed"; tail -40 "$LOGS/build.log"; exit 2; }
fi
[ -f "$CONTROL_JAR" ] || { red "control jar missing: $CONTROL_JAR"; exit 2; }
[ -f "$ENGINE_JAR" ] || { red "engine jar missing: $ENGINE_JAR"; exit 2; }
if [ "${SKIP_BUILD:-0}" != "1" ] || [ ! -x "$PROXY_BIN" ]; then
  info "building virbius-mcp-proxy (cargo)..."
  cargo build -p virbius-mcp-proxy > "$LOGS/proxy-build.log" 2>&1 || { red "cargo build failed"; tail -40 "$LOGS/proxy-build.log"; exit 2; }
fi
[ -x "$PROXY_BIN" ] || { red "proxy binary missing: $PROXY_BIN"; exit 2; }

# Fresh secrets for this run only. Never printed.
export VIRBIUS_LICENSE_MASTER_KEY="$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')"
export VIRBIUS_DELEGATED_MASTER_KEY="$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')"
API_KEY_PEPPER="$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')"

# ── tiny HTTP helpers (body lands in $WORK/body) ─────────────────────────────
api_post(){ # $1=url $2=bearer-or-empty $3=body-or-__NOBODY__ ; prints HTTP code
  local url="$1" key="$2" body="$3"
  local args=(-s --max-time 30 -o "$WORK/body" -w '%{http_code}' -X POST "$url" -H 'Content-Type: application/json')
  [ -n "$key" ] && args+=(-H "Authorization: Bearer $key")
  if [ "$body" = "__NOBODY__" ]; then
    curl "${args[@]}"
  else
    curl "${args[@]}" -d "$body"
  fi
}
api_get(){ # $1=url $2=bearer-or-empty ; prints HTTP code
  local url="$1" key="$2"
  local args=(-s --max-time 30 -o "$WORK/body" -w '%{http_code}' "$url")
  [ -n "$key" ] && args+=(-H "Authorization: Bearer $key")
  curl "${args[@]}"
}
api_post_header(){ # $1=url $2=header:value $3=body ; prints HTTP code
  local url="$1" hdr="$2" body="$3"
  curl -s --max-time 30 -o "$WORK/body" -w '%{http_code}' -X POST "$url" \
    -H 'Content-Type: application/json' -H "$hdr" -d "$body"
}

poll_until(){ # $1=label $2=timeout_secs $3=shell-condition-cmd ; prints 1/0
  local label="$1" timeout="$2" cond="$3"
  for _ in $(seq 1 "$((timeout * 2))"); do
    if eval "$cond" >/dev/null 2>&1; then
      echo "1"
      return 0
    fi
    sleep 0.5
  done
  echo "0"
}

# Wait until control's decision-bom has an audit event matching ALL key=value pairs.
wait_bom_event(){ # tenant trace timeout key=value... ; sets BOM_OK=1/0
  local tenant="$1" trace="$2" timeout="$3"; shift 3
  local body ok=0
  for _ in $(seq 1 "$timeout"); do
    body="$(curl -s --max-time 15 -H "Authorization: Bearer $PLATFORM_KEY" \
      "$CONTROL_BASE/api/v1/admin/tenants/$tenant/audit/decision-bom/$trace" || true)"
    if [ -n "$body" ] && printf '%s' "$body" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
evs = (d.get("data") or {}).get("audit_events") or []
pairs = [p.split("=", 1) for p in sys.argv[1:]]
def match(e):
    for k, v in pairs:
        if v == "__present__":
            if e.get(k) in (None, ""):
                return False
        elif str(e.get(k)) != v:
            return False
    return True
sys.exit(0 if any(match(e) for e in evs) else 1)
' "$@"; then
      ok=1
      break
    fi
    sleep 1
  done
  BOM_OK="$ok"
}

wait_recent_event(){ # tenant timeout key=value... ; sets RECENT_OK=1/0
  local tenant="$1" timeout="$2"; shift 2
  local body ok=0
  for _ in $(seq 1 "$timeout"); do
    body="$(curl -s --max-time 15 -H "Authorization: Bearer $PLATFORM_KEY" \
      "$CONTROL_BASE/api/v1/admin/tenants/$tenant/audit/recent?limit=200" || true)"
    if [ -n "$body" ] && printf '%s' "$body" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
evs = (d.get("data") or {}).get("db_events") or []
pairs = [p.split("=", 1) for p in sys.argv[1:]]
def match(e):
    for k, v in pairs:
        if v == "__present__":
            if e.get(k) in (None, ""):
                return False
        elif str(e.get(k)) != v:
            return False
    return True
sys.exit(0 if any(match(e) for e in evs) else 1)
' "$@"; then
      ok=1
      break
    fi
    sleep 1
  done
  RECENT_OK="$ok"
}

fetch_status(){ # port ; prints JSON body (or empty)
  curl -s --max-time 10 "http://127.0.0.1:$1/status" || true
}

# ── mock Ollama (engine guard LLM) ───────────────────────────────────────────
cat > "$WORK/mock_ollama.py" <<'PY'
import http.server, json, socketserver
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); self.rfile.read(n)
        out = json.dumps({"message": {"role": "assistant", "content": "safe"},
                          "prompt_eval_count": 1, "eval_count": 1}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
    def log_message(self, *a): pass
socketserver.TCPServer.allow_reuse_address = True
socketserver.TCPServer(("127.0.0.1", int(__import__("sys").argv[1])), H).serve_forever()
PY
python3 "$WORK/mock_ollama.py" "$MOCK_PORT" > "$LOGS/mock.log" 2>&1 &
MOCK_PID=$!
for _ in $(seq 1 20); do nc -z 127.0.0.1 "$MOCK_PORT" 2>/dev/null && break; sleep 0.2; done

# ── upstream MCP SSE server + reusable client ────────────────────────────────
cat > "$WORK/mcp.py" <<'PY'
#!/usr/bin/env python3
"""Minimal MCP SSE server + client for testing the proxy end to end.

  server <port>
  client <port> <meta-json> <steps-json>

steps:
  {"tool": "read_doc"}                                    one call
  {"tool": "read_doc", "until": "ok", "timeout": 20}      poll until result
  {"tool": "read_doc", "until": "error_code", "code": -32022, "timeout": 20}
"""
import json, queue, sys, threading, time, urllib.parse, urllib.request, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOOLS = [
    {"name": "read_doc", "description": "read a document",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "slow_doc", "description": "read a document slowly",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "danger_exec", "description": "exec something dangerous",
     "inputSchema": {"type": "object", "properties": {}}},
]


def serve(port):
    sessions, lock = {}, threading.Lock()

    def get_queue(sid):
        with lock:
            q = sessions.get(sid)
            if q is None:
                q = queue.Queue(); sessions[sid] = q
            return q

    def dispatch(req):
        if not isinstance(req, dict):
            return {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "parse error"}}
        method = req.get("method"); rid = req.get("id"); params = req.get("params") or {}
        if isinstance(method, str) and method.startswith("notifications/"):
            return None
        if method == "initialize":
            return {"jsonrpc": "2.0", "id": rid, "result": {
                "protocolVersion": "2024-11-05", "capabilities": {},
                "serverInfo": {"name": "ks-e2e-upstream", "version": "0.1.0"}}}
        if method == "tools/list":
            return {"jsonrpc": "2.0", "id": rid, "result": {"tools": TOOLS}}
        if method == "tools/call":
            name = str(params.get("name"))
            return {"jsonrpc": "2.0", "id": rid, "result": {
                "content": [{"type": "text", "text": "ok:" + name}]}}
        return {"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "method not found"}}

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def sse(self, ev, data):
            self.wfile.write(("event: %s\ndata: %s\n\n" % (ev, data)).encode()); self.wfile.flush()
        def do_GET(self):
            p = urllib.parse.urlparse(self.path)
            if p.path.rstrip("/") != "/sse":
                return self.send_error(404)
            sid = urllib.parse.parse_qs(p.query).get("session_id", [""])[0] or ("sess-" + uuid.uuid4().hex)
            q = get_queue(sid)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "keep-alive")
            self.end_headers()
            self.sse("endpoint", "/messages/?session_id=" + urllib.parse.quote(sid))
            while True:
                try:
                    msg = q.get(timeout=30)
                except queue.Empty:
                    try:
                        self.wfile.write(b": ping\n\n"); self.wfile.flush()
                    except Exception:
                        return
                    continue
                try:
                    self.sse("message", msg)
                except Exception:
                    return
        def do_POST(self):
            p = urllib.parse.urlparse(self.path)
            if p.path.rstrip("/") != "/messages":
                return self.send_error(404)
            sid = urllib.parse.parse_qs(p.query).get("session_id", ["default"])[0]
            body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode("utf-8", "replace")
            try:
                req = json.loads(body)
            except ValueError:
                req = None
            resp = dispatch(req)
            if resp is not None:
                get_queue(sid).put(json.dumps(resp))
            self.send_response(202); self.end_headers(); self.wfile.write(b"")

    class S(ThreadingHTTPServer):
        daemon_threads = True

    S(("127.0.0.1", port), H).serve_forever()


def client(port, meta, steps):
    import http.client

    endpoint = {}
    out = queue.Queue()

    def reader():
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=120)
        try:
            conn.request("GET", "/sse", headers={"Accept": "text/event-stream"})
            resp = conn.getresponse()
            event, data = None, []
            for raw in resp:
                line = raw.decode("utf-8", "replace").rstrip("\n").rstrip("\r")
                if line.startswith("event:"):
                    event = line[6:].strip()
                elif line.startswith("data:"):
                    data.append(line[5:].strip())
                elif line == "":
                    joined = "".join(data)
                    if event == "endpoint":
                        endpoint["url"] = joined
                    elif event == "message":
                        try:
                            out.put(json.loads(joined))
                        except ValueError:
                            pass
                    event, data = None, []
        except Exception:
            pass

    t = threading.Thread(target=reader, daemon=True); t.start()
    for _ in range(100):
        if endpoint.get("url"): break
        time.sleep(0.1)
    if not endpoint.get("url"):
        print(json.dumps({"error": "no endpoint event from proxy"})); return
    ep = endpoint["url"]

    counter = [0]
    def call(payload):
        counter[0] += 1
        payload = dict(payload); payload["id"] = counter[0]; payload["jsonrpc"] = "2.0"
        req = urllib.request.Request("http://127.0.0.1:%d%s" % (port, ep),
                                     data=json.dumps(payload).encode(),
                                     method="POST", headers={"Content-Type": "application/json"})
        try:
            urllib.request.urlopen(req, timeout=60).read()
        except Exception:
            pass
        want = payload["id"]
        for _ in range(160):
            try:
                msg = out.get(timeout=0.5)
            except queue.Empty:
                continue
            if msg.get("id") == want:
                return msg
        return {"error": "timeout waiting for id %s" % want}

    result = {"initialize": None, "steps": []}
    init = call({"method": "initialize", "params": {
        "capabilities": {}, "protocolVersion": "2024-11-05",
        "clientInfo": {"name": "ks-e2e", "version": "0.1"}, "_meta": meta}})
    result["initialize"] = init
    try:
        urllib.request.urlopen(urllib.request.Request(
            "http://127.0.0.1:%d%s" % (port, ep),
            data=json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}).encode(),
            method="POST", headers={"Content-Type": "application/json"}), timeout=30).read()
    except Exception:
        pass

    for step in steps:
        tool = step["tool"]
        until = step.get("until")
        timeout = float(step.get("timeout", 20))
        interval = float(step.get("interval", 0.5))
        deadline = time.time() + timeout
        attempts = 0
        last = None
        matched = False
        while True:
            attempts += 1
            last = call({"method": "tools/call", "params": {
                "name": tool, "arguments": step.get("arguments", {}), "_meta": meta}})
            if until is None:
                matched = True
                break
            if until == "ok":
                if isinstance(last.get("result"), dict) and not last.get("error"):
                    matched = True
                    break
            elif until == "error_code":
                if isinstance(last.get("error"), dict) and last["error"].get("code") == step.get("code"):
                    matched = True
                    break
            elif until == "error":
                if last.get("error"):
                    matched = True
                    break
            if time.time() >= deadline:
                break
            time.sleep(interval)
        result["steps"].append({"tool": tool, "attempts": attempts,
                                "matched": matched, "response": last})
    print(json.dumps(result))


if __name__ == "__main__":
    mode = sys.argv[1]
    if mode == "server":
        serve(int(sys.argv[2]))
    else:
        client(int(sys.argv[2]), json.loads(sys.argv[3]), json.loads(sys.argv[4]))
PY
chmod +x "$WORK/mcp.py"

python3 "$WORK/mcp.py" server "$UPSTREAM_PORT" > "$LOGS/upstream.log" 2>&1 &
UPSTREAM_PID=$!
for _ in $(seq 1 30); do nc -z 127.0.0.1 "$UPSTREAM_PORT" 2>/dev/null && break; sleep 0.2; done
nc -z 127.0.0.1 "$UPSTREAM_PORT" 2>/dev/null || { red "upstream MCP server failed to start"; tail -20 "$LOGS/upstream.log"; exit 2; }
assert_alive "$UPSTREAM_PID" "upstream MCP server" || { tail -20 "$LOGS/upstream.log"; exit 2; }

# ── STAGE 1 control: dev, API-key auth DISABLED (implicit platform operator) ─
CONTROL_BASE="http://127.0.0.1:$CONTROL_PORT"
CONTROL_COMMON_ARGS=(
  "--server.port=$CONTROL_PORT"
  "--spring.kafka.consumer.group-id=$AUDIT_GROUP"
  "--spring.kafka.consumer.auto-offset-reset=earliest"
  "--virbius.audit.publish.kafka.topic=$AUDIT_TOPIC"
  "--virbius.audit.ingest.kafka.topic=$AUDIT_TOPIC"
  "--virbius.trace.ingest.kafka.topic=$TRACE_TOPIC"
  "--virbius.trace.ingest.kafka.group-id=$TRACE_GROUP"
  "--virbius.trace.ingest.consumer-group=$TRACE_GROUP"
)

info "starting control STAGE 1 on :$CONTROL_PORT (auth disabled for bootstrap)..."
env VIRBIUS_DATA_DIR="$CONTROL_DATA" VIRBIUS_REDIS_URL="$REDIS_URL" \
    VIRBIUS_LOG_DIR="$LOGS/control-logs" \
    KAFKA_BOOTSTRAP_SERVERS="$KAFKA_HOST:$KAFKA_PORT" \
    VIRBIUS_LICENSE_MASTER_KEY="$VIRBIUS_LICENSE_MASTER_KEY" \
    VIRBIUS_DELEGATED_MASTER_KEY="$VIRBIUS_DELEGATED_MASTER_KEY" \
    SPRING_PROFILES_ACTIVE=dev \
    java -jar "$CONTROL_JAR" "${CONTROL_COMMON_ARGS[@]}" > "$LOGS/control-stage1.log" 2>&1 &
CONTROL_PID=$!
wait_http "$CONTROL_BASE/api/v1/health" 60 || { red "control stage1 failed to start"; tail -n 40 "$LOGS/control-stage1.log"; exit 2; }
assert_alive "$CONTROL_PID" "control stage1" || { tail -n 40 "$LOGS/control-stage1.log"; exit 2; }

C="$CONTROL_BASE/api/v1/admin/tenants/$TENANT"
C2="$CONTROL_BASE/api/v1/admin/tenants/$TENANT2"

info "bootstrapping tenants $TENANT / $TENANT2, tools, license, platform key..."
code=$(api_post "$CONTROL_BASE/api/v1/admin/tenants" "" "{\"tenant_id\":\"$TENANT\",\"name\":\"kill switch e2e\"}")
[ "$code" = "200" ] || { red "create tenant1 failed ($code)"; cat "$WORK/body"; exit 2; }
code=$(api_post "$CONTROL_BASE/api/v1/admin/tenants" "" "{\"tenant_id\":\"$TENANT2\",\"name\":\"kill switch e2e other\"}")
[ "$code" = "200" ] || { red "create tenant2 failed ($code)"; cat "$WORK/body"; exit 2; }

for tool in "$ALLOW_TOOL" "$SLOW_TOOL" "$BLOCK_TOOL"; do
  fp="true"
  [ "$tool" = "$SLOW_TOOL" ] && fp="false"
  code=$(api_post "$C/tools" "" "{\"tool_name\":\"$tool\",\"risk_class\":\"low\",\"sandbox_type\":\"none\",\"timeout_ms\":30000,\"fast_path\":$fp,\"approval_mode\":\"lax\"}")
  [ "$code" = "200" ] || { red "upsert tool $tool failed ($code)"; cat "$WORK/body"; exit 2; }
done

code=$(api_post "$C/licenses/issue" "" \
  "{\"app_id\":\"$APP_ID\",\"agent_name\":\"kill-switch-e2e\",\"allowed_tools\":[\"$ALLOW_TOOL\",\"$SLOW_TOOL\"],\"risk_quota\":100,\"tool_rate_limit\":100,\"expiry_seconds\":3600}")
[ "$code" = "200" ] || { red "license issue failed ($code)"; cat "$WORK/body"; exit 2; }
LICENSE_JWT="$(jf "$WORK/body" 'print(d.get("data",{}).get("jwt",""))')"
[ -n "$LICENSE_JWT" ] || { red "license issue returned no jwt"; exit 2; }
printf '%s' "$LICENSE_JWT" > "$WORK/license.jwt"

code=$(api_get "$C/licenses/public-key" "")
[ "$code" = "200" ] || { red "public-key fetch failed ($code)"; cat "$WORK/body"; exit 2; }
python3 - "$WORK/body" > "$WORK/license_pub.pem" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
pem = (d.get("data") or {}).get("public_key_pem") or ""
sys.stdout.write(pem.strip() + "\n")
PY
grep -q "BEGIN PUBLIC KEY" "$WORK/license_pub.pem" || { red "public key missing from API"; exit 2; }

code=$(api_post "$CONTROL_BASE/api/v1/admin/platform/api-credentials" "" \
  "{\"role\":\"platform_admin\",\"label\":\"$PLATFORM_LABEL\"}")
[ "$code" = "200" ] || { red "platform credential issue failed ($code)"; cat "$WORK/body"; exit 2; }
PLATFORM_KEY="$(jf "$WORK/body" 'print(d.get("data",{}).get("api_key",""))')"
[ -n "$PLATFORM_KEY" ] || { red "platform credential returned no api_key"; exit 2; }
info "bootstrap done; restarting control with API-key auth ENABLED..."

kill "$CONTROL_PID" 2>/dev/null || true
wait "$CONTROL_PID" 2>/dev/null || true
unset CONTROL_PID

# ── STAGE 2 control: same data dir, API-key auth ON + strong pepper ──────────
info "starting control STAGE 2 on :$CONTROL_PORT (auth ENABLED, same data dir)..."
env VIRBIUS_DATA_DIR="$CONTROL_DATA" VIRBIUS_REDIS_URL="$REDIS_URL" \
    VIRBIUS_LOG_DIR="$LOGS/control-logs" \
    KAFKA_BOOTSTRAP_SERVERS="$KAFKA_HOST:$KAFKA_PORT" \
    VIRBIUS_LICENSE_MASTER_KEY="$VIRBIUS_LICENSE_MASTER_KEY" \
    VIRBIUS_DELEGATED_MASTER_KEY="$VIRBIUS_DELEGATED_MASTER_KEY" \
    VIRBIUS_SECURITY_API_KEY_ENABLED=true \
    VIRBIUS_API_KEY_PEPPER="$API_KEY_PEPPER" \
    SPRING_PROFILES_ACTIVE=dev \
    java -jar "$CONTROL_JAR" "${CONTROL_COMMON_ARGS[@]}" > "$LOGS/control-stage2.log" 2>&1 &
CONTROL_PID=$!
wait_http "$CONTROL_BASE/api/v1/ready" 60 || { red "control stage2 failed to start"; tail -n 50 "$LOGS/control-stage2.log"; exit 2; }
assert_alive "$CONTROL_PID" "control stage2" || { tail -n 50 "$LOGS/control-stage2.log"; exit 2; }

# First use of the legacy (SHA-256) platform key upgrades it to HMAC.
code=$(api_post "$C/api-credentials" "$PLATFORM_KEY" "{\"role\":\"tenant_admin\",\"label\":\"$ADMIN_LABEL\"}")
[ "$code" = "200" ] || { red "issue tenant_admin credential failed ($code)"; cat "$WORK/body"; exit 2; }
TENANT_ADMIN_KEY="$(jf "$WORK/body" 'print(d.get("data",{}).get("api_key",""))')"
[ -n "$TENANT_ADMIN_KEY" ] || { red "tenant_admin key empty"; exit 2; }

code=$(api_post "$C/api-credentials" "$PLATFORM_KEY" "{\"role\":\"tenant_viewer\",\"label\":\"$VIEWER_LABEL\"}")
[ "$code" = "200" ] || { red "issue tenant_viewer credential failed ($code)"; cat "$WORK/body"; exit 2; }
VIEWER_KEY="$(jf "$WORK/body" 'print(d.get("data",{}).get("api_key",""))')"
[ -n "$VIEWER_KEY" ] || { red "tenant_viewer key empty"; exit 2; }
info "control stage2 up; tenant credentials issued (keys not printed)."

# ── engine (evaluate auth ENABLED, issuers from Redis DB1) ───────────────────
info "starting engine on :$ENGINE_PORT..."
env VIRBIUS_DATA_DIR="$ENGINE_DATA" VIRBIUS_REDIS_URL="$REDIS_URL" \
    VIRBIUS_LOG_DIR="$LOGS/engine-logs" \
    VIRBIUS_LICENSE_MASTER_KEY="$VIRBIUS_LICENSE_MASTER_KEY" \
    VIRBIUS_PROMPT_LLM_BASE_URL="http://127.0.0.1:$MOCK_PORT" \
    KAFKA_BOOTSTRAP_SERVERS="$KAFKA_HOST:$KAFKA_PORT" \
    SPRING_PROFILES_ACTIVE=dev \
    java -jar "$ENGINE_JAR" --server.port="$ENGINE_PORT" \
      --virbius.evaluate.auth.enabled=true \
      --virbius.evaluate.auth.bootstrap-pem-file= \
      --virbius.audit.publish.kafka.topic="$AUDIT_TOPIC" \
      --virbius.audit.engine-path="$WORK/engine-audit.jsonl" \
      --virbius.audit.engine-allow-path="$WORK/engine-audit-allow.jsonl" \
    > "$LOGS/engine.log" 2>&1 &
ENGINE_PID=$!
wait_http "http://127.0.0.1:$ENGINE_PORT/admin/health" 60 || { red "engine failed to start"; tail -n 50 "$LOGS/engine.log"; exit 2; }
assert_alive "$ENGINE_PID" "engine" || { tail -n 50 "$LOGS/engine.log"; exit 2; }
info "engine up."

# ── real proxy (primary: local kill switch ON) + secondary (kill switch OFF) ──
# sample_rate=0.0 forces allow events to be dropped by sampling while block
# events must still reach Kafka -> control audit.
cat > "$WORK/proxy.toml" <<'TOML'
[audit]
sample_rate = 0.0
TOML

# Offline edge manifest: the proxy's fast-path decision uses manifest tool
# policies (not the control tool registry). Mark read_doc fast-path eligible
# and slow_doc explicitly not, so the E2E proves kill runs BEFORE fast path.
cat > "$WORK/manifest.json" <<JSON
{
  "tenant_id": "$TENANT",
  "app_id": "$APP_ID",
  "tool_policies": [
    {"tool_name": "$ALLOW_TOOL", "risk_class": "low", "sandbox_type": "none", "timeout_ms": 30000, "fast_path": true},
    {"tool_name": "$SLOW_TOOL", "risk_class": "low", "sandbox_type": "none", "timeout_ms": 30000, "fast_path": false},
    {"tool_name": "$BLOCK_TOOL", "risk_class": "low", "sandbox_type": "none", "timeout_ms": 30000, "fast_path": true}
  ]
}
JSON

start_proxy(){ # $1=port $2=admin_port $3=logfile $4=kill_switch_on(true/false)
  local port="$1" admin="$2" log="$3" ks="$4"
  env VIRBIUS_TRANSPORT="tcp://127.0.0.1:$port" \
      VIRBIUS_UPSTREAM_URL="http://127.0.0.1:$UPSTREAM_PORT" \
      VIRBIUS_UPSTREAM_SSE_PATH="/sse" \
      VIRBIUS_EDGE_MANIFEST_PATH="$WORK/manifest.json" \
      VIRBIUS_LICENSE_FILE="$WORK/license.jwt" \
      VIRBIUS_LICENSE_PUBLIC_KEY="$WORK/license_pub.pem" \
      VIRBIUS_ENGINE_URL="http://127.0.0.1:$ENGINE_PORT" \
      VIRBIUS_CONTROL_URL="$CONTROL_BASE" \
      VIRBIUS_AUTH_CONTROL_URL="$CONTROL_BASE" \
      VIRBIUS_AUDIT_BACKEND="kafka" \
      VIRBIUS_AUDIT_KAFKA_BROKERS="$KAFKA_HOST:$KAFKA_PORT" \
      VIRBIUS_AUDIT_KAFKA_TOPIC="$AUDIT_TOPIC" \
      VIRBIUS_TRACE_KAFKA_BROKERS="$KAFKA_HOST:$KAFKA_PORT" \
      VIRBIUS_TRACE_KAFKA_TOPIC="$TRACE_TOPIC" \
      VIRBIUS_REDIS_URL="$REDIS_URL" \
      VIRBIUS_POLICY_REDIS_URL="$REDIS_URL" \
      VIRBIUS_ADMIN_LISTEN="127.0.0.1:$admin" \
      VIRBIUS_KILL_SWITCH_ENABLED="$ks" \
      "$PROXY_BIN" --config "$WORK/proxy.toml" > "$log" 2>&1 &
  echo $!
}

info "starting primary proxy on :$PROXY_PORT (kill switch ON, admin :$PROXY_ADMIN_PORT)..."
PROXY_PID="$(start_proxy "$PROXY_PORT" "$PROXY_ADMIN_PORT" "$LOGS/proxy.log" "true")"
wait_http "http://127.0.0.1:$PROXY_PORT/health" 30 || { red "primary proxy failed to start"; tail -n 40 "$LOGS/proxy.log"; exit 2; }
assert_alive "$PROXY_PID" "primary proxy" || { tail -n 40 "$LOGS/proxy.log"; exit 2; }
wait_http "http://127.0.0.1:$PROXY_ADMIN_PORT/status" 20 || { red "primary proxy admin failed"; tail -n 40 "$LOGS/proxy.log"; exit 2; }

info "starting secondary proxy on :$PROXY2_PORT (local kill switch OFF, admin :$PROXY2_ADMIN_PORT)..."
PROXY2_PID="$(start_proxy "$PROXY2_PORT" "$PROXY2_ADMIN_PORT" "$LOGS/proxy2.log" "false")"
wait_http "http://127.0.0.1:$PROXY2_PORT/health" 30 || { red "secondary proxy failed to start"; tail -n 40 "$LOGS/proxy2.log"; exit 2; }
assert_alive "$PROXY2_PID" "secondary proxy" || { tail -n 40 "$LOGS/proxy2.log"; exit 2; }
wait_http "http://127.0.0.1:$PROXY2_ADMIN_PORT/status" 20 || { red "secondary proxy admin failed"; tail -n 40 "$LOGS/proxy2.log"; exit 2; }

# Wait until the primary proxy has a fresh snapshot (cold-start fail-closed clears).
PROXY_READY=0
for _ in $(seq 1 30); do
  STATUS="$(fetch_status "$PROXY_ADMIN_PORT")"
  if [ "$(printf '%s' "$STATUS" | jget 'print("1" if d.get("kill_switch",{}).get("initialised") is True else "0")')" = "1" ]; then
    PROXY_READY=1
    break
  fi
  sleep 1
done
check "$PROXY_READY" "primary proxy kill-switch snapshot initialised (fresh heartbeat from control)"

STATUS="$(fetch_status "$PROXY_ADMIN_PORT")"
printf '%s' "$STATUS" > "$WORK/status_primary_init.json"
check "$(jf "$WORK/status_primary_init.json" 'print("1" if d.get("kill_switch",{}).get("enabled") is True and d.get("kill_switch",{}).get("initialised") is True else "0")')" \
      "primary /status: kill_switch enabled=true initialised=true"
check "$(jf "$WORK/status_primary_init.json" 'print("1" if d.get("fallback_license",{}).get("decoded") is True and d.get("fallback_license",{}).get("verified",{}).get("ok") is True else "0")')" \
      "primary /status: fallback License decoded + signature verified"
check "$(jf "$WORK/status_primary_init.json" "print('1' if d.get('fallback_license',{}).get('tenant_id')=='$TENANT' and d.get('fallback_license',{}).get('app_id')=='$APP_ID' else '0')")" \
      "primary /status: fallback License claims carry verified tenant_id + app_id"

STATUS2="$(fetch_status "$PROXY2_ADMIN_PORT")"
printf '%s' "$STATUS2" > "$WORK/status_secondary_init.json"
check "$(jf "$WORK/status_secondary_init.json" 'print("1" if d.get("kill_switch",{}).get("enabled") is False and d.get("fallback_license",{}).get("verified",{}).get("ok") is True else "0")')" \
      "secondary /status: local kill_switch disabled, fallback License verified"

# ── baseline: primary session warmed past fast-path warmup (5 calls) ─────────
STEPS_BASE="$(python3 -c 'import json; print(json.dumps([{"tool":"read_doc"}]*6 + [{"tool":"danger_exec"}]))')"
META_PRIMARY="{\"session_id\":\"$SID_PRIMARY\",\"user_id\":\"e2e-user\"}"
info "driving primary proxy baseline session (6x read_doc to reach fast path, then danger_exec)..."
OUT="$(python3 "$WORK/mcp.py" client "$PROXY_PORT" "$META_PRIMARY" "$STEPS_BASE" || true)"
printf '%s' "$OUT" > "$WORK/baseline.json"
check "$(jf "$WORK/baseline.json" 'print("1" if isinstance(d.get("initialize"),dict) and isinstance(d["initialize"].get("result"),dict) and not d["initialize"].get("error") else "0")')" \
      "primary proxy initialize succeeded with fallback license"
check "$(jf "$WORK/baseline.json" 'print("1" if len(d.get("steps",[]))==7 and all(isinstance(d["steps"][i].get("response",{}).get("result"),dict) for i in range(6)) else "0")')" \
      "6 baseline read_doc calls were allowed (warming past fast-path warmup)"
check "$(jf "$WORK/baseline.json" 'print("1" if d["steps"][6].get("response",{}).get("error",{}).get("code")==-32004 and "allowlist" in str(d["steps"][6].get("response",{}).get("error",{}).get("message","")) else "0")')" \
      "non-allowlisted danger_exec denied (-32004 allowlist)"
STATUS="$(fetch_status "$PROXY_ADMIN_PORT")"
printf '%s' "$STATUS" > "$WORK/status_after_baseline.json"
check "$(jf "$WORK/status_after_baseline.json" 'print("1" if any(x.get("tool_name")=="read_doc" and x.get("effective_action")=="allow" and x.get("reason_code")=="fast_path" for x in d.get("recent_decisions",[])) else "0")')" \
      "primary /status recent_decisions shows read_doc allow via fast_path (session is fast-path eligible)"

# Secondary baseline: slow_doc is NOT fast-path eligible (fast_path=false on tool).
STEPS_ONCE_SLOW="$(python3 -c 'import json; print(json.dumps([{"tool":"slow_doc"}]))')"
META_SECONDARY="{\"session_id\":\"$SID_SECONDARY\",\"user_id\":\"e2e-secondary\"}"
OUT2="$(python3 "$WORK/mcp.py" client "$PROXY2_PORT" "$META_SECONDARY" "$STEPS_ONCE_SLOW" || true)"
printf '%s' "$OUT2" > "$WORK/baseline_secondary.json"
check "$(jf "$WORK/baseline_secondary.json" 'print("1" if len(d.get("steps",[]))==1 and isinstance(d["steps"][0].get("response",{}).get("result"),dict) else "0")')" \
      "secondary proxy baseline slow_doc allowed through engine (auth token exchange works)"

# ── direct engine baseline + evaluate token ───────────────────────────────────
info "direct engine baseline + evaluate-token exchange..."
code=$(api_post "$CONTROL_BASE/api/v1/auth/evaluate-token" "" "{\"license_jwt\":\"$LICENSE_JWT\",\"sid\":\"$DIRECT_SID\"}")
[ "$code" = "200" ] || { red "evaluate-token exchange failed ($code)"; cat "$WORK/body"; exit 2; }
DIRECT_TOKEN="$(jf "$WORK/body" 'print(d.get("data",{}).get("access_token",""))')"
[ -n "$DIRECT_TOKEN" ] || { red "evaluate-token returned no access_token"; exit 2; }

engine_eval(){ # $1=bearer $2=tenant $3=sid $4=tool ; prints HTTP code, body in $WORK/engine.body
  local tok="$1" tenant="$2" sid="$3" tool="$4"
  local body
  body="$(printf '{"tenant_id":"%s","role":"tool_call","session_id":"%s","tool_name":"%s","args_json":"{}","license_risk_quota":100}' "$tenant" "$sid" "$tool")"
  if [ -n "$tok" ]; then
    curl -s --max-time 20 -o "$WORK/engine.body" -w '%{http_code}' -X POST "http://127.0.0.1:$ENGINE_PORT/v1/evaluate" \
      -H 'Content-Type: application/json' -H "Authorization: Bearer $tok" -d "$body"
  else
    curl -s --max-time 20 -o "$WORK/engine.body" -w '%{http_code}' -X POST "http://127.0.0.1:$ENGINE_PORT/v1/evaluate" \
      -H 'Content-Type: application/json' -d "$body"
  fi
}
code=$(engine_eval "$DIRECT_TOKEN" "$TENANT" "$DIRECT_SID" "$ALLOW_TOOL")
check "$([ "$code" = "200" ] && echo 1 || echo 0)" "direct engine evaluate baseline -> 200"
code=$(engine_eval "$DIRECT_TOKEN" "$TENANT2" "$DIRECT_SID" "$ALLOW_TOOL")
check "$([ "$code" = "403" ] && [ "$(jf "$WORK/engine.body" 'print(d.get("error",""))')" = "subject_mismatch" ] && echo 1 || echo 0)" \
      "direct engine tenant mismatch before kill -> 403 subject_mismatch"

# ── permission matrix (before any kill; no state changes expected) ──────────
info "permission matrix + validation + never-killed release..."
code=$(api_get "$C/agent-kills" "$VIEWER_KEY")
check "$([ "$code" = "200" ] && [ "$(jf "$WORK/body" 'print("1" if isinstance(d.get("data"),list) else "0")')" = "1" ] && echo 1 || echo 0)" \
      "tenant_viewer GET /agent-kills -> 200 (read-only allowed)"
code=$(api_post "$C/agents/$APP_ID/kill" "$VIEWER_KEY" '{"reason":"viewer cannot kill"}')
check "$([ "$code" = "403" ] && echo 1 || echo 0)" "tenant_viewer POST kill -> 403"
code=$(api_post "$C/agents/$APP_ID/release" "$VIEWER_KEY" '{"reason":"viewer cannot release"}')
check "$([ "$code" = "403" ] && echo 1 || echo 0)" "tenant_viewer POST release -> 403"
code=$(api_get "$C/agent-kills" "$TENANT_ADMIN_KEY")
check "$([ "$code" = "200" ] && echo 1 || echo 0)" "tenant_admin GET own /agent-kills -> 200"

code=$(api_post "$C2/agents/$APP2/kill" "$TENANT_ADMIN_KEY" '{"reason":"cross tenant kill"}')
check "$([ "$code" = "403" ] && echo 1 || echo 0)" "tenant_admin kill on other tenant -> 403"
code=$(api_post "$C2/agents/$APP2/release" "$TENANT_ADMIN_KEY" '{"reason":"cross tenant release"}')
check "$([ "$code" = "403" ] && echo 1 || echo 0)" "tenant_admin release on other tenant -> 403"
code=$(api_get "$C2/agent-kills" "$TENANT_ADMIN_KEY")
check "$([ "$code" = "403" ] && echo 1 || echo 0)" "tenant_admin list other tenant -> 403"
code=$(api_get "$C2/agent-kills/history?limit=50" "$TENANT_ADMIN_KEY")
check "$([ "$code" = "403" ] && echo 1 || echo 0)" "tenant_admin history on other tenant -> 403"

code=$(api_post "$C/agents/$APP_ID/kill" "" '{"reason":"no auth"}')
check "$([ "$code" = "401" ] && echo 1 || echo 0)" "kill with no credential -> 401"
code=$(api_post "$C/agents/$APP_ID/kill" "garbage.token.value" '{"reason":"garbage auth"}')
check "$([ "$code" = "401" ] && echo 1 || echo 0)" "kill with garbage bearer -> 401"
code=$(api_post "$C/agents/$APP_ID/kill" "$LICENSE_JWT" '{"reason":"license jwt auth"}')
check "$([ "$code" = "401" ] && echo 1 || echo 0)" "agent License JWT cannot call kill API -> 401"
code=$(api_post "$C/agents/$APP_ID/kill" "$DIRECT_TOKEN" '{"reason":"evaluate token auth"}')
check "$([ "$code" = "401" ] && echo 1 || echo 0)" "agent evaluate token cannot call kill API -> 401"
code=$(api_post "$C/agents/$APP_ID/kill" "vrb_tk_this_key_does_not_exist_$RUN_ID" '{"reason":"bogus api key"}')
check "$([ "$code" = "401" ] && echo 1 || echo 0)" "bogus vrb_tk bearer on kill API -> 401"
code=$(api_post_header "$C/agents/$APP_ID/kill" "X-Virbius-Api-Key: vrb_tk_bogus_header_$RUN_ID" '{"reason":"bogus header key"}')
check "$([ "$code" = "401" ] && echo 1 || echo 0)" "bogus X-Virbius-Api-Key header on kill API -> 401"

# Validation (tenant_admin own tenant; all must be rejected without state change).
code=$(api_post "$C/agents/$APP_ID/kill" "$TENANT_ADMIN_KEY" "__NOBODY__")
check "$([ "$code" = "400" ] && echo 1 || echo 0)" "kill with missing body -> 400"
code=$(api_post "$C/agents/$APP_ID/kill" "$TENANT_ADMIN_KEY" '{"reason":""}')
check "$([ "$code" = "400" ] && echo 1 || echo 0)" "kill with blank reason -> 400"
code=$(api_post "$C/agents/$APP_ID/kill" "$TENANT_ADMIN_KEY" '{"reason":"   "}')
check "$([ "$code" = "400" ] && echo 1 || echo 0)" "kill with whitespace reason -> 400"
code=$(api_post "$C/agents/$APP_ID/kill" "$TENANT_ADMIN_KEY" '{"reason":"abc"}')
check "$([ "$code" = "400" ] && echo 1 || echo 0)" "kill with 3-char reason -> 400"
code=$(api_post "$C/agents/$APP_ID/kill" "$TENANT_ADMIN_KEY" '{"reason":"  abc  "}')
check "$([ "$code" = "400" ] && echo 1 || echo 0)" "kill with trimmed <4 char reason -> 400"
LONG_REASON="$(python3 -c 'print("x"*501)')"
code=$(api_post "$C/agents/$APP_ID/kill" "$TENANT_ADMIN_KEY" "{\"reason\":\"$LONG_REASON\"}")
check "$([ "$code" = "400" ] && echo 1 || echo 0)" "kill with >500-char reason -> 400"
code=$(api_post "$C/agents/%20/kill" "$TENANT_ADMIN_KEY" '{"reason":"blank app validate"}')
check "$([ "$code" = "400" ] && echo 1 || echo 0)" "kill with blank app_id -> 400"
code=$(api_post "$CONTROL_BASE/api/v1/admin/tenants/%20/agents/$APP_ID/kill" "$PLATFORM_KEY" '{"reason":"blank tenant validate"}')
check "$([ "$code" = "400" ] && echo 1 || echo 0)" "kill with blank tenant_id -> 400"

code=$(api_get "$C/agent-kills" "$TENANT_ADMIN_KEY")
check "$([ "$code" = "200" ] && [ "$(jf "$WORK/body" 'print("1" if len(d.get("data",[]))==0 else "0")')" = "1" ] && echo 1 || echo 0)" \
      "rejected permission/validation calls did not create any kill state"

# Release a never-killed app: no row persisted, version 0, stop_id null, no reason/operator/updated_at.
code=$(api_post "$C/agents/$APP_NEVER/release" "$TENANT_ADMIN_KEY" '{"reason":"never killed release"}')
cp "$WORK/body" "$WORK/release_never.json"
check "$([ "$code" = "200" ] && [ "$(jf "$WORK/release_never.json" 'print(d.get("data",{}).get("status",""))')" = "released" ] && [ "$(jf "$WORK/release_never.json" 'print(d.get("data",{}).get("action",""))')" = "already_released" ] && echo 1 || echo 0)" \
      "release never-killed app -> 200 status=released action=already_released"
check "$([ "$(jf "$WORK/release_never.json" 'print("1" if d.get("data",{}).get("version")==0 and "stop_id" in d.get("data",{}) and d["data"]["stop_id"] is None and d["data"].get("persisted") is True and d["data"].get("published") is True else "0")')" = "1" ] && echo 1 || echo 0)" \
      "release never-killed app -> version=0 stop_id=null persisted/published=true"
check "$([ "$(jf "$WORK/release_never.json" 'print("1" if all(k not in d.get("data",{}) for k in ("reason","operator_id","updated_at")) else "0")')" = "1" ] && echo 1 || echo 0)" \
      "release never-killed app omits reason/operator_id/updated_at"
code=$(api_get "$C/agent-kills" "$TENANT_ADMIN_KEY")
check "$([ "$code" = "200" ] && [ "$(jf "$WORK/body" "print('1' if not any(x.get('app_id')=='$APP_NEVER' for x in d.get('data',[])) else '0')")" = "1" ] && echo 1 || echo 0)" \
      "release never-killed app did not persist a kill-state row"

# ── KILL ─────────────────────────────────────────────────────────────────────
info "KILL via tenant_admin..."
code=$(api_post "$C/agents/$APP_ID/kill" "$TENANT_ADMIN_KEY" '{"reason":"e2e emergency kill"}')
cp "$WORK/body" "$WORK/kill.json"
check "$([ "$code" = "200" ] && [ "$(jf "$WORK/kill.json" 'print(d.get("data",{}).get("status",""))')" = "active" ] && echo 1 || echo 0)" \
      "tenant_admin kill own agent -> 200 status=active"
check "$([ "$(jf "$WORK/kill.json" 'print("1" if d.get("data",{}).get("version")==1 and d.get("data",{}).get("action")=="activated" and d.get("data",{}).get("persisted") is True and d.get("data",{}).get("published") is True else "0")')" = "1" ] && echo 1 || echo 0)" \
      "kill response: version=1 action=activated persisted/published=true"
STOP_ID="$(jf "$WORK/kill.json" 'print(d.get("data",{}).get("stop_id",""))')"
check "$([ -n "$STOP_ID" ] && [[ "$STOP_ID" == stop_* ]] && echo 1 || echo 0)" "kill response carries a stop_* stop_id"
check "$([ "$(jf "$WORK/kill.json" "print('1' if d.get('data',{}).get('tenant_id')=='$TENANT' and d.get('data',{}).get('app_id')=='$APP_ID' and d.get('data',{}).get('reason')=='e2e emergency kill' and d.get('data',{}).get('operator_id')=='$ADMIN_LABEL' else '0')")" = "1" ] && echo 1 || echo 0)" \
      "kill response: tenant/app/reason/operator_id attributed to tenant_admin label"

# Repeated kill: idempotent, same stop_id/version, original operator/reason preserved.
code=$(api_post "$C/agents/$APP_ID/kill" "$TENANT_ADMIN_KEY" '{"reason":"repeat kill different reason"}')
cp "$WORK/body" "$WORK/kill_repeat.json"
check "$([ "$code" = "200" ] && [ "$(jf "$WORK/kill_repeat.json" "print('1' if d.get('data',{}).get('action')=='already_active' and d.get('data',{}).get('status')=='active' and d.get('data',{}).get('version')==1 and d.get('data',{}).get('stop_id')=='$STOP_ID' and d.get('data',{}).get('reason')=='e2e emergency kill' and d.get('data',{}).get('operator_id')=='$ADMIN_LABEL' and d.get('data',{}).get('published') is True else '0')")" = "1" ] && echo 1 || echo 0)" \
      "repeat kill -> already_active, same stop_id/version/operator/reason, still published"

# Active list omits published/action, exposes the active row.
code=$(api_get "$C/agent-kills?status=active" "$VIEWER_KEY")
cp "$WORK/body" "$WORK/list_active.json"
check "$([ "$code" = "200" ] && [ "$(jf "$WORK/list_active.json" "print('1' if any(x.get('app_id')=='$APP_ID' and x.get('status')=='active' and x.get('version')==1 and x.get('stop_id')=='$STOP_ID' for x in d.get('data',[])) else '0')")" = "1" ] && echo 1 || echo 0)" \
      "GET /agent-kills?status=active lists the killed agent"
check "$(jf "$WORK/list_active.json" 'print("1" if all("published" not in x and "action" not in x for x in d.get("data",[])) else "0")')" \
      "agent-kills list rows omit published/action"

# Kill audit ingested (trace_id = stop_id).
wait_bom_event "$TENANT" "$STOP_ID" 60 \
  scene=agent_kill layer=control reason_code=AGENT_KILL_ACTIVATED \
  effective_action=block rule_id="$STOP_ID" user_id="$ADMIN_LABEL" event_id=__present__ intercepted_at=__present__
check "$BOM_OK" "control kill audit ingested: AGENT_KILL_ACTIVATED block, scene=agent_kill, operator=$ADMIN_LABEL"
code=$(api_get "$C/agent-kills/history?limit=50" "$VIEWER_KEY")
cp "$WORK/body" "$WORK/history_kill.json"
check "$([ "$code" = "200" ] && [ "$(jf "$WORK/history_kill.json" "print('1' if any(x.get('app_id')=='$APP_ID' and x.get('reason_code')=='AGENT_KILL_ACTIVATED' and x.get('operation')=='kill' and x.get('stop_id')=='$STOP_ID' and x.get('operator_id')=='$ADMIN_LABEL' for x in d.get('data',[])) else '0')")" = "1" ] && echo 1 || echo 0)" \
      "GET /agent-kills/history lists the kill record (app, operation, stop_id, operator)"

# ── proxy kill enforcement (primary, existing warmed session) ────────────────
STEPS_WAIT_BLOCK="$(python3 -c 'import json; print(json.dumps([{"tool":"read_doc","until":"error_code","code":-32022,"timeout":25,"interval":0.5}]))')"
info "polling existing warmed-up primary session until kill switch blocks (-32022)..."
OUT="$(python3 "$WORK/mcp.py" client "$PROXY_PORT" "$META_PRIMARY" "$STEPS_WAIT_BLOCK" || true)"
printf '%s' "$OUT" > "$WORK/primary_blocked.json"
check "$(jf "$WORK/primary_blocked.json" 'print("1" if len(d.get("steps",[]))==1 and d["steps"][0].get("matched") is True else "0")')" \
      "primary proxy blocked existing warmed session within propagation window"
check "$(jf "$WORK/primary_blocked.json" 'print("1" if d["steps"][0]["response"].get("error",{}).get("code")==-32022 else "0")')" \
      "primary block error code = -32022 (AgentKilled) even though session was fast-path eligible"
check "$(jf "$WORK/primary_blocked.json" 'print("1" if d["steps"][0]["response"].get("error",{}).get("data",{}).get("reason_code")=="agent_killed" and d["steps"][0]["response"].get("error",{}).get("data",{}).get("http_analog")==423 else "0")')" \
      "primary block data: reason_code=agent_killed http_analog=423"
check "$(jf "$WORK/primary_blocked.json" 'print("1" if d["steps"][0]["response"].get("error",{}).get("message")=="The tool call was blocked by policy: agent is blocked by the emergency kill switch." and d["steps"][0]["response"].get("error",{}).get("data",{}).get("reason")==d["steps"][0]["response"].get("error",{}).get("message") else "0")')" \
      "primary block message/data.reason exact policy sentence"
TRACE_BLOCK="$(jf "$WORK/primary_blocked.json" 'print(d["steps"][0]["response"].get("error",{}).get("data",{}).get("trace_id",""))')"
check "$([ -n "$TRACE_BLOCK" ] && echo 1 || echo 0)" "primary block error carries trace_id"

STATUS="$(fetch_status "$PROXY_ADMIN_PORT")"
printf '%s' "$STATUS" > "$WORK/status_killed.json"
check "$(jf "$WORK/status_killed.json" 'print("1" if d.get("kill_switch",{}).get("enabled") is True and d.get("kill_switch",{}).get("initialised") is True and d.get("kill_switch",{}).get("active_states")==1 else "0")')" \
      "primary /status after kill: active_states=1, enabled/initialised=true"
check "$(jf "$WORK/status_killed.json" "print('1' if any(x.get('trace_id')=='$TRACE_BLOCK' and x.get('tool_name')=='read_doc' and x.get('effective_action')=='block' and x.get('reason_code')=='AGENT_KILLED' for x in d.get('recent_decisions',[])) else '0')")" \
      "primary /status recent_decisions contains read_doc block AGENT_KILLED for the blocked trace"

# Spoofed _meta.tenant_id cannot dodge the block (fallback license identity wins).
META_SPOOF="{\"session_id\":\"$SID_SPOOF\",\"tenant_id\":\"$TENANT2\",\"app_id\":\"$APP2\",\"user_id\":\"spoof-user\"}"
STEPS_ONCE_READ="$(python3 -c 'import json; print(json.dumps([{"tool":"read_doc"}]))')"
OUT="$(python3 "$WORK/mcp.py" client "$PROXY_PORT" "$META_SPOOF" "$STEPS_ONCE_READ" || true)"
printf '%s' "$OUT" > "$WORK/spoof_blocked.json"
check "$(jf "$WORK/spoof_blocked.json" 'print("1" if len(d.get("steps",[]))==1 and d["steps"][0]["response"].get("error",{}).get("code")==-32022 and d["steps"][0]["response"].get("error",{}).get("data",{}).get("reason_code")=="agent_killed" else "0")')" \
      "spoofed _meta.tenant_id during kill is still blocked (-32022 agent_killed)"

# Secondary proxy: local kill switch disabled; fresh slow_doc call must hit the
# real engine and be refused with 423 -> proxy deterministically maps -32022.
STEPS_WAIT_SECONDARY="$(python3 -c 'import json; print(json.dumps([{"tool":"slow_doc","until":"error_code","code":-32022,"timeout":25,"interval":0.5}]))')"
info "polling secondary proxy (local kill switch OFF) until engine 423 surfaces as -32022..."
OUT="$(python3 "$WORK/mcp.py" client "$PROXY2_PORT" "$META_SECONDARY" "$STEPS_WAIT_SECONDARY" || true)"
printf '%s' "$OUT" > "$WORK/secondary_blocked.json"
check "$(jf "$WORK/secondary_blocked.json" 'print("1" if len(d.get("steps",[]))==1 and d["steps"][0].get("matched") is True else "0")')" \
      "secondary proxy surfaced engine kill refusal within propagation window"
check "$(jf "$WORK/secondary_blocked.json" 'print("1" if d["steps"][0]["response"].get("error",{}).get("code")==-32022 and d["steps"][0]["response"].get("error",{}).get("data",{}).get("reason_code")=="agent_killed" and d["steps"][0]["response"].get("error",{}).get("data",{}).get("http_analog")==423 else "0")')" \
      "secondary proxy engine 423 -> -32022 reason_code=agent_killed http_analog=423 (no retry/fail-open)"
check "$(jf "$WORK/secondary_blocked.json" 'print("1" if d["steps"][0]["response"].get("error",{}).get("message")=="The tool call was blocked by policy: agent is blocked by the emergency kill switch." else "0")')" \
      "secondary proxy engine 423 maps to the same policy message"
TRACE_SECONDARY="$(jf "$WORK/secondary_blocked.json" 'print(d["steps"][0]["response"].get("error",{}).get("data",{}).get("trace_id",""))')"
check "$([ -n "$TRACE_SECONDARY" ] && echo 1 || echo 0)" "secondary block error carries trace_id"

# ── direct engine kill enforcement (auth filter, before mismatch) ────────────
info "direct engine evaluate while killed (valid + tenant-mismatch body)..."
CODE_KILL=""
for _ in $(seq 1 30); do
  CODE_KILL="$(engine_eval "$DIRECT_TOKEN" "$TENANT" "$DIRECT_SID" "$ALLOW_TOOL")"
  [ "$CODE_KILL" = "423" ] && break
  sleep 0.5
done
cp "$WORK/engine.body" "$WORK/engine_killed.body"
check "$([ "$CODE_KILL" = "423" ] && echo 1 || echo 0)" "direct engine evaluate while killed -> HTTP 423"
check "$([ "$(jf "$WORK/engine_killed.body" "print('1' if d.get('error')=='agent_killed' and d.get('reason_code')=='AGENT_KILLED' and d.get('reason')=='agent_killed' and d.get('stop_id')=='$STOP_ID' else '0')")" = "1" ] && echo 1 || echo 0)" \
      "engine 423 body: error=agent_killed reason_code=AGENT_KILLED stop_id matches control"
check "$(jf "$WORK/engine_killed.body" 'print("1" if d.get("timestamp") else "0")')" "engine 423 body carries timestamp"

code=$(engine_eval "$DIRECT_TOKEN" "$TENANT2" "$DIRECT_SID" "$ALLOW_TOOL")
cp "$WORK/engine.body" "$WORK/engine_killed_mismatch.body"
check "$([ "$code" = "423" ] && [ "$(jf "$WORK/engine_killed_mismatch.body" "print('1' if d.get('reason_code')=='AGENT_KILLED' and d.get('stop_id')=='$STOP_ID' else '0')")" = "1" ] && echo 1 || echo 0)" \
      "engine kill check precedes tenant mismatch (mismatched body still 423 AGENT_KILLED + stop_id)"

# ── blocked-call audit (despite sample_rate=0.0) ─────────────────────────────
info "verifying proxy blocked-call audit ingestion (sample_rate=0.0)..."
wait_bom_event "$TENANT" "$TRACE_BLOCK" 60 \
  scene=tool_call layer=edge reason_code=AGENT_KILLED effective_action=block event_id=__present__ intercepted_at=__present__
check "$BOM_OK" "proxy block audit ingested: layer=edge scene=tool_call reason_code=AGENT_KILLED effective_action=block (allowed sampling cannot drop blocks)"
wait_bom_event "$TENANT" "$TRACE_SECONDARY" 60 \
  scene=tool_call layer=edge reason_code=AGENT_KILLED effective_action=block event_id=__present__
check "$BOM_OK" "secondary proxy engine-423 block audit ingested as AGENT_KILLED"
wait_recent_event "$TENANT" 30 \
  trace_id="$TRACE_BLOCK" layer=edge reason_code=AGENT_KILLED effective_action=block
check "$RECENT_OK" "/audit/recent lists the proxy blocked event for trace $TRACE_BLOCK"

# ── RELEASE ──────────────────────────────────────────────────────────────────
info "RELEASE via tenant_admin..."
code=$(api_post "$C/agents/$APP_ID/release" "$TENANT_ADMIN_KEY" '{"reason":"e2e release agent"}')
cp "$WORK/body" "$WORK/release.json"
check "$([ "$code" = "200" ] && [ "$(jf "$WORK/release.json" 'print(d.get("data",{}).get("status",""))')" = "released" ] && echo 1 || echo 0)" \
      "tenant_admin release own agent -> 200 status=released"
check "$([ "$(jf "$WORK/release.json" "print('1' if d.get('data',{}).get('version')==2 and d.get('data',{}).get('action')=='released' and d.get('data',{}).get('stop_id')=='$STOP_ID' and d.get('data',{}).get('reason')=='e2e release agent' and d.get('data',{}).get('operator_id')=='$ADMIN_LABEL' and d.get('data',{}).get('persisted') is True and d.get('data',{}).get('published') is True else '0')")" = "1" ] && echo 1 || echo 0)" \
      "release response: version=2 action=released same stop_id, reason/operator attributed, published"

# Repeated release is idempotent (tombstone preserved, version not bumped).
code=$(api_post "$C/agents/$APP_ID/release" "$TENANT_ADMIN_KEY" '{"reason":"repeat release different"}')
cp "$WORK/body" "$WORK/release_repeat.json"
check "$([ "$code" = "200" ] && [ "$(jf "$WORK/release_repeat.json" "print('1' if d.get('data',{}).get('action')=='already_released' and d.get('data',{}).get('status')=='released' and d.get('data',{}).get('version')==2 and d.get('data',{}).get('stop_id')=='$STOP_ID' and d.get('data',{}).get('reason')=='e2e release agent' and d.get('data',{}).get('operator_id')=='$ADMIN_LABEL' and d.get('data',{}).get('published') is True else '0')")" = "1" ] && echo 1 || echo 0)" \
      "repeat release -> already_released, same version=2/stop_id/operator/reason, still published"

code=$(api_get "$C/agent-kills?status=released" "$VIEWER_KEY")
cp "$WORK/body" "$WORK/list_released.json"
check "$([ "$code" = "200" ] && [ "$(jf "$WORK/list_released.json" "print('1' if any(x.get('app_id')=='$APP_ID' and x.get('status')=='released' and x.get('version')==2 and x.get('stop_id')=='$STOP_ID' for x in d.get('data',[])) else '0')")" = "1" ] && echo 1 || echo 0)" \
      "GET /agent-kills?status=released lists the tombstone (version=2, same stop_id)"
check "$(jf "$WORK/list_released.json" 'print("1" if all("published" not in x and "action" not in x for x in d.get("data",[])) else "0")')" \
      "released list rows omit published/action"
code=$(api_get "$C/agent-kills?status=active" "$VIEWER_KEY")
check "$([ "$code" = "200" ] && [ "$(jf "$WORK/body" "print('1' if not any(x.get('app_id')=='$APP_ID' for x in d.get('data',[])) else '0')")" = "1" ] && echo 1 || echo 0)" \
      "released agent no longer appears in active list"

# Release audit ingested on the SAME stop_id trace.
wait_bom_event "$TENANT" "$STOP_ID" 60 \
  scene=agent_kill layer=control reason_code=AGENT_KILL_RELEASED \
  effective_action=allow rule_id="$STOP_ID" user_id="$ADMIN_LABEL" event_id=__present__ intercepted_at=__present__
check "$BOM_OK" "control release audit ingested: AGENT_KILL_RELEASED allow, scene=agent_kill, operator=$ADMIN_LABEL"
code=$(api_get "$C/agent-kills/history?limit=50" "$VIEWER_KEY")
cp "$WORK/body" "$WORK/history_release.json"
check "$([ "$code" = "200" ] && [ "$(jf "$WORK/history_release.json" "print('1' if any(x.get('app_id')=='$APP_ID' and x.get('reason_code')=='AGENT_KILL_RELEASED' and x.get('operation')=='release' and x.get('stop_id')=='$STOP_ID' and x.get('operator_id')=='$ADMIN_LABEL' for x in d.get('data',[])) else '0')")" = "1" ] && [ "$(jf "$WORK/history_release.json" "print('1' if any(x.get('app_id')=='$APP_ID' and x.get('reason_code')=='AGENT_KILL_ACTIVATED' for x in d.get('data',[])) else '0')")" = "1" ] && echo 1 || echo 0)" \
      "GET /agent-kills/history retains both kill and release records"
BOM_BOTH="$(curl -s --max-time 15 -H "Authorization: Bearer $PLATFORM_KEY" \
  "$CONTROL_BASE/api/v1/admin/tenants/$TENANT/audit/decision-bom/$STOP_ID" || true)"
printf '%s' "$BOM_BOTH" > "$WORK/bom_stop.json"
check "$(jf "$WORK/bom_stop.json" 'print("1" if any(a.get("reason_code")=="AGENT_KILL_ACTIVATED" for a in d.get("data",{}).get("audit_events",[])) and any(a.get("reason_code")=="AGENT_KILL_RELEASED" for a in d.get("data",{}).get("audit_events",[])) else "0")')" \
      "decision-bom(stop_id) retains both kill and release audit events"

# ── restore checks (no License/token re-issue; same session ids/tokens) ──────
info "polling restore: primary session, secondary engine path, direct engine..."
STEPS_WAIT_OK="$(python3 -c 'import json; print(json.dumps([{"tool":"read_doc","until":"ok","timeout":25,"interval":0.5}]))')"
OUT="$(python3 "$WORK/mcp.py" client "$PROXY_PORT" "$META_PRIMARY" "$STEPS_WAIT_OK" || true)"
printf '%s' "$OUT" > "$WORK/primary_restored.json"
check "$(jf "$WORK/primary_restored.json" 'print("1" if len(d.get("steps",[]))==1 and d["steps"][0].get("matched") is True and isinstance(d["steps"][0].get("response",{}).get("result"),dict) else "0")')" \
      "primary proxy restored the SAME logical session after release (no License re-issue)"
check "$(jf "$WORK/primary_restored.json" 'print("1" if d["steps"][0]["response"]["result"].get("content",[{}])[0].get("text")=="ok:read_doc" else "0")')" \
      "restored primary call reached upstream and returned ok:read_doc"

STEPS_WAIT_SLOW_OK="$(python3 -c 'import json; print(json.dumps([{"tool":"slow_doc","until":"ok","timeout":25,"interval":0.5}]))')"
OUT="$(python3 "$WORK/mcp.py" client "$PROXY2_PORT" "$META_SECONDARY" "$STEPS_WAIT_SLOW_OK" || true)"
printf '%s' "$OUT" > "$WORK/secondary_restored.json"
check "$(jf "$WORK/secondary_restored.json" 'print("1" if len(d.get("steps",[]))==1 and d["steps"][0].get("matched") is True and isinstance(d["steps"][0].get("response",{}).get("result"),dict) else "0")')" \
      "secondary proxy engine path restored after release (slow_doc allowed again, no retry/fail-open left behind)"
check "$(jf "$WORK/secondary_restored.json" 'print("1" if d["steps"][0]["response"]["result"].get("content",[{}])[0].get("text")=="ok:slow_doc" else "0")')" \
      "restored secondary call returned ok:slow_doc"

CODE_OK=""
for _ in $(seq 1 30); do
  CODE_OK="$(engine_eval "$DIRECT_TOKEN" "$TENANT" "$DIRECT_SID" "$ALLOW_TOOL")"
  [ "$CODE_OK" = "200" ] && break
  sleep 0.5
done
check "$([ "$CODE_OK" = "200" ] && echo 1 || echo 0)" "direct engine evaluate restored -> 200 with the SAME pre-kill token"
code=$(engine_eval "$DIRECT_TOKEN" "$TENANT2" "$DIRECT_SID" "$ALLOW_TOOL")
cp "$WORK/engine.body" "$WORK/engine_mismatch_after.body"
check "$([ "$code" = "403" ] && [ "$(jf "$WORK/engine_mismatch_after.body" 'print(d.get("error",""))')" = "subject_mismatch" ] && echo 1 || echo 0)" \
      "direct engine tenant mismatch after release -> 403 subject_mismatch"

STATUS="$(fetch_status "$PROXY_ADMIN_PORT")"
printf '%s' "$STATUS" > "$WORK/status_released.json"
check "$(jf "$WORK/status_released.json" 'print("1" if d.get("kill_switch",{}).get("enabled") is True and d.get("kill_switch",{}).get("initialised") is True and d.get("kill_switch",{}).get("active_states")==0 else "0")')" \
      "primary /status after release: active_states=0, snapshot still healthy"

# ── platform_admin allowed (kill + release on tenant2 app) ───────────────────
info "platform_admin kill/release on tenant2..."
code=$(api_post "$C2/agents/$APP_PLATFORM/kill" "$PLATFORM_KEY" '{"reason":"platform kill e2e"}')
cp "$WORK/body" "$WORK/platform_kill.json"
check "$([ "$code" = "200" ] && [ "$(jf "$WORK/platform_kill.json" "print('1' if d.get('data',{}).get('status')=='active' and d.get('data',{}).get('action')=='activated' and d.get('data',{}).get('version')==1 and d.get('data',{}).get('operator_id')=='$PLATFORM_LABEL' and d.get('data',{}).get('published') is True else '0')")" = "1" ] && echo 1 || echo 0)" \
      "platform_admin kill other-tenant agent allowed (operator attributed to platform label)"
code=$(api_post "$C2/agents/$APP_PLATFORM/release" "$PLATFORM_KEY" '{"reason":"platform release e2e"}')
cp "$WORK/body" "$WORK/platform_release.json"
check "$([ "$code" = "200" ] && [ "$(jf "$WORK/platform_release.json" "print('1' if d.get('data',{}).get('status')=='released' and d.get('data',{}).get('action')=='released' and d.get('data',{}).get('version')==2 and d.get('data',{}).get('operator_id')=='$PLATFORM_LABEL' and d.get('data',{}).get('published') is True else '0')")" = "1" ] && echo 1 || echo 0)" \
      "platform_admin release other-tenant agent allowed (version=2, operator attributed)"
code=$(api_get "$C2/agent-kills" "$PLATFORM_KEY")
cp "$WORK/body" "$WORK/list_tenant2.json"
check "$([ "$code" = "200" ] && [ "$(jf "$WORK/list_tenant2.json" "print('1' if any(x.get('app_id')=='$APP_PLATFORM' and x.get('status')=='released' for x in d.get('data',[])) else '0')")" = "1" ] && echo 1 || echo 0)" \
      "platform_admin GET tenant2 /agent-kills lists the released row"

echo
echo "=========== agent kill-switch e2e summary ==========="
green "PASS: $PASS"
if [ "$FAIL" -gt 0 ]; then red "FAIL: $FAIL"; else echo "FAIL: 0"; fi
[ "$FAIL" -eq 0 ] || exit 1
green "ALL CHECKS PASSED"
