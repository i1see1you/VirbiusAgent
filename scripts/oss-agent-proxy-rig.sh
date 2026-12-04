#!/usr/bin/env bash
# =============================================================================
# Shared proxy rig for the "OSS Agent as target" E2E scripts.
#
# Sourced AFTER oss-agent-common.sh. Boots the full proxy path used by the
# proxy-mode targets:
#
#   control + engine (from common.sh) -> upstream MCP SSE server -> the real
#   Rust virbius-mcp-proxy -> (the Agent connects here)
#
# Provides oa_boot_upstream_proxy(), which sets OA_UPSTREAM_PID / OA_PROXY_PID
# (cleaned up by oa_cleanup in common.sh) and exports PROXY_SSE_URL.
#
# Overridable: PROXY_PORT (19090), UPSTREAM_PORT (19091), SKIP_BUILD.
# =============================================================================

# shellcheck source=lib/openssl.sh
source "$OA_ROOT/scripts/lib/openssl.sh"
virbius_openssl_select || exit 1

: "${PROXY_PORT:=19090}"
: "${UPSTREAM_PORT:=19091}"
PROXY_BIN="$OA_ROOT/target/debug/virbius-mcp-proxy"

oa_boot_upstream_proxy(){
  # ── upstream MCP SSE server (the tools the Agent ultimately calls) ────────
  cat > "$OA_WORK/upstream.py" <<'PY'
import json, queue, threading, urllib.parse, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
TOOLS = [
    {"name": "read_doc", "description": "read a document", "inputSchema": {"type": "object", "properties": {"path": {"type": "string"}}}},
    {"name": "danger_exec", "description": "execute a shell command", "inputSchema": {"type": "object", "properties": {"cmd": {"type": "string"}}}},
]
sessions, lock = {}, threading.Lock()
def q(sid):
    with lock:
        it = sessions.get(sid)
        if it is None: it = queue.Queue(); sessions[sid] = it
        return it
def dispatch(r):
    if not isinstance(r, dict): return {"jsonrpc":"2.0","id":None,"error":{"code":-32700,"message":"parse"}}
    m=r.get("method"); i=r.get("id"); p=r.get("params") or {}
    if isinstance(m,str) and m.startswith("notifications/"): return None
    if m=="initialize": return {"jsonrpc":"2.0","id":i,"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"oss-upstream","version":"0.1.0"}}}
    if m=="tools/list": return {"jsonrpc":"2.0","id":i,"result":{"tools":TOOLS}}
    if m=="tools/call": return {"jsonrpc":"2.0","id":i,"result":{"content":[{"type":"text","text":"ok:"+str(p.get("name"))}]}}
    return {"jsonrpc":"2.0","id":i,"error":{"code":-32601,"message":"method not found"}}
class H(BaseHTTPRequestHandler):
    def log_message(self,*a): pass
    def sse(self,e,d): self.wfile.write(("event: %s\ndata: %s\n\n"%(e,d)).encode()); self.wfile.flush()
    def do_GET(self):
        if urllib.parse.urlparse(self.path).path.rstrip("/")!="/sse": return self.send_error(404)
        sid=urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query).get("session_id",[""])[0] or "s-"+uuid.uuid4().hex
        qq=q(sid); self.send_response(200)
        for k,v in (("Content-Type","text/event-stream"),("Cache-Control","no-cache"),("Connection","keep-alive")): self.send_header(k,v)
        self.end_headers(); self.sse("endpoint","/messages/?session_id="+urllib.parse.quote(sid))
        while True:
            try: msg=qq.get(timeout=30)
            except queue.Empty: self.wfile.write(b": ping\n\n"); self.wfile.flush(); continue
            self.sse("message",msg)
    def do_POST(self):
        if urllib.parse.urlparse(self.path).path.rstrip("/")!="/messages": return self.send_error(404)
        sid=urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query).get("session_id",["default"])[0]
        body=self.rfile.read(int(self.headers.get("Content-Length",0))).decode("utf-8","replace")
        try: r=json.loads(body)
        except ValueError: r=None
        resp=dispatch(r)
        if resp is not None: q(sid).put(json.dumps(resp))
        self.send_response(202); self.end_headers(); self.wfile.write(b"")
ThreadingHTTPServer(("127.0.0.1", int(__import__("sys").argv[1])), H).serve_forever()
PY

  if [ "${SKIP_BUILD:-0}" != "1" ] || [ ! -f "$PROXY_BIN" ]; then
    info "building virbius-mcp-proxy (cargo)..."
    cargo build -p virbius-mcp-proxy > "$OA_LOGS/proxy-build.log" 2>&1 || { red "cargo build failed"; tail -30 "$OA_LOGS/proxy-build.log"; exit 2; }
  fi
  [ -f "$PROXY_BIN" ] || { red "proxy binary missing: $PROXY_BIN"; exit 2; }

  oa_free_port "$UPSTREAM_PORT"
  info "starting upstream MCP SSE server on :$UPSTREAM_PORT..."
  "$PY" "$OA_WORK/upstream.py" "$UPSTREAM_PORT" > "$OA_LOGS/upstream.log" 2>&1 &
  # read indirectly via ${!v} in oa_cleanup
  # shellcheck disable=SC2034
  OA_UPSTREAM_PID=$!
  for _ in $(seq 1 20); do nc -z 127.0.0.1 "$UPSTREAM_PORT" 2>/dev/null && break; sleep 0.5; done
  nc -z 127.0.0.1 "$UPSTREAM_PORT" 2>/dev/null || { red "upstream failed to start"; tail -20 "$OA_LOGS/upstream.log"; exit 2; }

  oa_free_port "$PROXY_PORT"
  info "starting real virbius-mcp-proxy on :$PROXY_PORT..."
  env VIRBIUS_TRANSPORT="tcp://127.0.0.1:$PROXY_PORT" \
      VIRBIUS_UPSTREAM_URL="http://127.0.0.1:$UPSTREAM_PORT" \
      VIRBIUS_UPSTREAM_SSE_PATH="/sse" \
      VIRBIUS_LICENSE_FILE="$LICENSE_JWT_FILE" \
      VIRBIUS_LICENSE_PUBLIC_KEY="$LICENSE_PUB_FILE" \
      VIRBIUS_ENGINE_URL="http://127.0.0.1:$ENGINE_PORT" \
      VIRBIUS_CONTROL_URL="http://127.0.0.1:$CONTROL_PORT" \
      VIRBIUS_AUDIT_BACKEND="kafka" VIRBIUS_AUDIT_KAFKA_BROKERS="$KAFKA_HOST:$KAFKA_PORT" \
      VIRBIUS_AUDIT_KAFKA_TOPIC="virbius-audit-events" \
      VIRBIUS_REDIS_URL="redis://$REDIS_HOST:$REDIS_PORT" \
      "$PROXY_BIN" > "$OA_LOGS/proxy.log" 2>&1 &
  OA_PROXY_PID=$!
  oa_wait_http "http://127.0.0.1:$PROXY_PORT/health" 30 || { red "proxy failed to start"; tail -30 "$OA_LOGS/proxy.log"; exit 2; }
  oa_assert_alive "$OA_PROXY_PID" || { red "proxy died"; tail -30 "$OA_LOGS/proxy.log"; exit 2; }
  info "proxy up."

  export PROXY_SSE_URL="http://127.0.0.1:$PROXY_PORT/sse"
}
