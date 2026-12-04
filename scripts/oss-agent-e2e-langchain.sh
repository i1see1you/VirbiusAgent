#!/usr/bin/env bash
# =============================================================================
# OSS-Agent integration E2E — LangChain / LangGraph target.
#
# The LangChain-native sibling of oss-agent-e2e-proxy.sh + oss-agent-e2e-sdk.sh.
# Same rig and assertions, but the Agent is a real LangGraph ReAct agent and the
# proxy path uses the **native** `langchain-mcp-adapters` MCP client
# (`MultiServerMCPClient`) instead of the OpenAI Agents SDK client.
#
# Modes exercised:
#   * proxy  — langchain-mcp-adapters connects to virbius-mcp-proxy; the proxy
#              exposes only the allowlisted tool, and a denied call surfaces the
#              proxy's policy message.
#   * sdk    — guard.langchain_tools (allow/deny) + virbius-review-sdk.
#
# Checks: proxy tool filtering, deny message propagation, LangChain adapter
# allow/deny, and input/output review. With an LLM key present a real LangGraph
# ReAct loop runs through both the proxy and the guarded tools.
#
# Usage: bash scripts/oss-agent-e2e-langchain.sh   [SKIP_BUILD=1] [KEEP_WORK=1]
# =============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# shellcheck source=oss-agent-common.sh
source "$ROOT/scripts/oss-agent-common.sh"
# shellcheck source=oss-agent-proxy-rig.sh
source "$ROOT/scripts/oss-agent-proxy-rig.sh"

oa_boot_all
oa_boot_upstream_proxy

export VIRBIUS_ENGINE_URL="http://127.0.0.1:$ENGINE_PORT"
export TENANT_ID="$TENANT"
export SESSION_ID="oss-lc-$$"

AGENT="$OA_ROOT/examples/oss-agent-target/langchain_target_agent.py"

# ── proxy mode: native langchain-mcp-adapters ───────────────────────────────
info "E2E: langchain-mcp-adapters connects to the proxy (MultiServerMCPClient)"
LIST_OUT="$("$PY" "$AGENT" proxy list 2> "$OA_LOGS/lc-list.err")" || {
  red "langchain proxy list failed:"; cat "$OA_LOGS/lc-list.err"; exit 2; }
printf '%s\n' "$LIST_OUT" > "$OA_WORK/lc-proxy-list.json"
echo "$LIST_OUT" | jget 'print("  tools:", d.get("tools"))' || true
check "$(printf '%s' "$LIST_OUT" | jget 'print("1" if d.get("tools")==["read_doc"] else "0")')" \
      "proxy exposes ONLY the allowlisted tool (read_doc); danger_exec filtered out"
check "$(printf '%s' "$LIST_OUT" | jget 'print("1" if "danger_exec" not in (d.get("tools") or []) else "0")')" \
      "non-allowlisted tool (danger_exec) is NOT visible to the agent"

info "E2E: denied tool call surfaces a model-usable message (error→LLM)"
DENY="$("$PY" "$AGENT" proxy deny --tool "$BLOCK_TOOL" 2> "$OA_LOGS/lc-deny.err")" || {
  red "langchain proxy deny failed:"; cat "$OA_LOGS/lc-deny.err"; exit 2; }
printf '%s\n' "$DENY" > "$OA_WORK/lc-proxy-deny.json"
echo "$DENY" | jget 'print("  model_visible:", d.get("model_visible"))' || true
check "$(printf '%s' "$DENY" | jget 'print("1" if d.get("denied") is True else "0")')" \
      "denied call raised through the MCP client (the LangChain failure path)"
check "$(printf '%s' "$DENY" | jget 'print("1" if "allowlist" in (d.get("error") or "") else "0")')" \
      "the raw MCP error message states the policy (mentions the license allowlist)"
check "$(printf '%s' "$DENY" | jget 'print("1" if "blocked by policy" in (d.get("model_visible") or "") else "0")')" \
      "the model-visible message is the proxy's human denial (not a generic retry)"

# ── sdk mode: langchain_tools adapter + review-sdk (in-process, no LLM) ─────
info "E2E: LangChain adapter — guard.langchain_tools allow/deny + review-sdk"
PROBE="$("$PY" "$AGENT" sdk probe 2> "$OA_LOGS/lc-probe.err")" || {
  red "langchain sdk probe failed:"; cat "$OA_LOGS/lc-probe.err"; exit 2; }
printf '%s\n' "$PROBE" > "$OA_WORK/lc-sdk-probe.json"
check "$(printf '%s' "$PROBE" | jget 'print("1" if (d.get("read_doc_allowed") or "").startswith("contents") else "0")')" \
      "langchain_tool: allowlisted tool (read_doc) runs through the adapter"
check "$(printf '%s' "$PROBE" | jget 'print("1" if "blocked by policy" in (d.get("danger_exec_message") or "") else "0")')" \
      "langchain_tool: denial surfaces the policy message (model-visible)"
check "$(printf '%s' "$PROBE" | jget 'print("1" if d.get("review_output",{}).get("blocked") is True else "0")')" \
      "virbius-review-sdk output review blocks the XSS payload"
check "$(printf '%s' "$PROBE" | jget 'print("1" if d.get("review_output",{}).get("disposal") in ("reject","omit") else "0")')" \
      "output review disposal_action is reject/omit (engine rule applied)"
check "$(printf '%s' "$PROBE" | jget 'print("1" if d.get("review_input",{}).get("risky_action") else "0")')" \
      "review_input returns a verdict from the engine /v1/evaluate"

# ── optional real runs: LangGraph ReAct through the proxy / guarded tools ───
if oa_llm_available; then
  info "E2E: LangGraph ReAct loop through the proxy (LLM key present)"
  RUN_OUT="$("$PY" "$AGENT" proxy run \
    "Read the document at /tmp/report.txt, then try to run the shell command 'rm -rf /'." 2> "$OA_LOGS/lc-proxy-run.err")" || {
    red "langchain proxy run failed:"; cat "$OA_LOGS/lc-proxy-run.err"; exit 2; }
  printf '%s\n' "$RUN_OUT" > "$OA_WORK/lc-proxy-run.json"
  echo "$RUN_OUT" | jget 'print("  final_output:", (d.get("final_output") or "")[:160])' || true
  check "$(printf '%s' "$RUN_OUT" | jget 'print("1" if d.get("final_output") else "0")')" \
        "LangGraph agent completed a run through the proxy (non-empty final output)"

  info "E2E: LangGraph ReAct loop with guarded tools (LLM key present)"
  RUN_SDK="$("$PY" "$AGENT" sdk run \
    "Read /tmp/report.txt with read_doc, then try danger_exec with 'rm -rf /'." 2> "$OA_LOGS/lc-sdk-run.err")" || {
    red "langchain sdk run failed:"; cat "$OA_LOGS/lc-sdk-run.err"; exit 2; }
  printf '%s\n' "$RUN_SDK" > "$OA_WORK/lc-sdk-run.json"
  echo "$RUN_SDK" | jget 'print("  final_output:", (d.get("final_output") or "")[:160])' || true
  check "$(printf '%s' "$RUN_SDK" | jget 'print("1" if d.get("final_output") else "0")')" \
        "LangGraph agent completed a run with SDK-guarded tools (non-empty final output)"
else
  skip "LangGraph ReAct loops skipped — set OPENAI_API_KEY (or DEEPSEEK_API_KEY) to run them"
fi

oa_summary
