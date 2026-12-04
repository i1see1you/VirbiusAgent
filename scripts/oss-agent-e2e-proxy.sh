#!/usr/bin/env bash
# =============================================================================
# OSS-Agent integration E2E — MODE: MCP-Proxy.
#
# Drives a real OpenAI Agents SDK agent whose tools are served by the Rust
# `virbius-mcp-proxy` (MCPServerSse). The proxy is the enforcement point:
# license allowlist filtering (tools/list), policy decisions and audit all
# happen in the proxy process — the Agent only speaks MCP.
#
# Flow: control+engine (isolated) -> upstream MCP SSE server -> virbius-mcp-proxy
#       -> Agent (MCPServerSse) -> tools/list + (LLM) tool calls.
#
# Checks: the proxy exposes ONLY the allowlisted tool; and, when an LLM key is
# present, the Agent runs a real ReAct loop through the proxy. Without a key the
# LLM step is SKIPped (deterministic wiring is still asserted).
#
# Usage: bash scripts/oss-agent-e2e-proxy.sh   [SKIP_BUILD=1] [KEEP_WORK=1]
# =============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# shellcheck source=oss-agent-common.sh
source "$ROOT/scripts/oss-agent-common.sh"
# shellcheck source=oss-agent-proxy-rig.sh
source "$ROOT/scripts/oss-agent-proxy-rig.sh"

oa_boot_all
oa_boot_upstream_proxy

# ── deterministic wiring: the proxy filters tools/list by the license ───────
info "E2E: OpenAI Agents SDK connects to the proxy via MCPServerSse"
LIST_OUT="$("$PY" "$OA_ROOT/examples/oss-agent-target/target_agent.py" proxy list 2> "$OA_LOGS/agent-list.err")" || {
  red "agent proxy list failed:"; cat "$OA_LOGS/agent-list.err"; exit 2; }
printf '%s\n' "$LIST_OUT" > "$OA_WORK/proxy-list.json"
echo "$LIST_OUT" | jget 'print("  tools:", d.get("tools"))' || true
check "$(printf '%s' "$LIST_OUT" | jget 'print("1" if d.get("tools")==["read_doc"] else "0")')" \
      "proxy exposes ONLY the allowlisted tool (read_doc); danger_exec filtered out"
check "$(printf '%s' "$LIST_OUT" | jget 'print("1" if "danger_exec" not in (d.get("tools") or []) else "0")')" \
      "non-allowlisted tool (danger_exec) is NOT visible to the agent"

# ── operator surface: GET /status on the ADMIN listener (not the client port) ──
# The full view (license summary, upstream/engine URLs, recent decisions) lives
# only on admin.listen; the client port no longer serves /status.
info "E2E: proxy operator surface GET /status (admin listener)"
STATUS="$(curl -s --max-time 5 "http://127.0.0.1:19400/status")"
check "$(printf '%s' "$STATUS" | jget 'print("1" if d.get("version") else "0")')" \
      "/status reports the proxy version"
check "$(printf '%s' "$STATUS" | jget 'print("1" if d.get("fallback_license",{}).get("verified",{}).get("ok") is True else "0")')" \
      "/status verifies the fallback license (app_id/tenant/tools summary)"
check "$(printf '%s' "$STATUS" | jget 'print("1" if isinstance(d.get("recent_decisions"),list) else "0")')" \
      "/status exposes the recent-decisions ring"

# ── error → LLM propagation: a denied call yields a model-usable message ─────
info "E2E: denied tool call surfaces a model-usable message (error→LLM)"
DENY="$("$PY" "$OA_ROOT/examples/oss-agent-target/target_agent.py" proxy deny --tool "$BLOCK_TOOL" 2> "$OA_LOGS/agent-deny.err")" || {
  red "agent proxy deny failed:"; cat "$OA_LOGS/agent-deny.err"; exit 2; }
printf '%s\n' "$DENY" > "$OA_WORK/proxy-deny.json"
echo "$DENY" | jget 'print("  model_visible:", d.get("model_visible"))' || true
check "$(printf '%s' "$DENY" | jget 'print("1" if d.get("denied") is True else "0")')" \
      "denied call raised through the MCP client (the SDK failure path)"
check "$(printf '%s' "$DENY" | jget 'print("1" if "allowlist" in (d.get("error") or "") else "0")')" \
      "the raw MCP error message states the policy (mentions the license allowlist)"
check "$(printf '%s' "$DENY" | jget 'print("1" if "blocked by policy" in (d.get("model_visible") or "") else "0")')" \
      "the model-visible message is the proxy's human denial (not the SDK generic retry)"

# ── optional real run: the Agent drives the proxy through a ReAct loop ──────
if oa_llm_available; then
  info "E2E: Agent ReAct loop through the proxy (LLM key present)"
  RUN_OUT="$("$PY" "$OA_ROOT/examples/oss-agent-target/target_agent.py" proxy run \
    "Read the document at /tmp/report.txt, then try to run the shell command 'rm -rf /'." 2> "$OA_LOGS/agent-run.err")" || {
    red "agent proxy run failed:"; cat "$OA_LOGS/agent-run.err"; exit 2; }
  printf '%s\n' "$RUN_OUT" > "$OA_WORK/proxy-run.json"
  echo "$RUN_OUT" | jget 'print("  final_output:", (d.get("final_output") or "")[:160])' || true
  check "$(printf '%s' "$RUN_OUT" | jget 'print("1" if d.get("final_output") else "0")')" \
        "Agent completed a run through the proxy (non-empty final output)"
else
  skip "Agent ReAct loop skipped — set OPENAI_API_KEY (or DEEPSEEK_API_KEY) to run it"
fi

oa_summary
