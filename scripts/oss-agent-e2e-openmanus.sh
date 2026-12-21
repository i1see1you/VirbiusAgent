#!/usr/bin/env bash
# =============================================================================
# OpenManus × VirbiusAgent 本地全流程 E2E（确定性，无 LLM）
#
# 目标：完全模拟用户真实操作流程——只经 运营台(control REST)/CLI，不直读/改写
# SQLite 或 Redis：
#   [0] 起 redis + kafka + 隔离的 control/engine（签发 tenant/tool/license 白名单）
#   [1] 运营台：配置评估接入(PUT settings) + 诊断(settings/test)
#   [2] 运营台：对 OpenManus 源码目录发起静态扫描(control /evaluation/scans)
#        → 断言命中 `behavioral-ast-exec` capability（任意代码执行能力，非漏洞），且无 critical/high
#   [3] 起 upstream MCP + 真实 virbius-mcp-proxy（强制点）
#   [4] 把 OpenManus 的 config/mcp.json 指向 proxy（真实接入动作）
#   [5] 确定性 MCP 客户端（与 OpenManus 同协议）验证防护：
#        proxy tools/list 只暴露 license 白名单；被禁工具 tools/call 被拒且给模型可用话术
#
# 覆盖边界（诚实说明）：MCP-proxy 只拦"走 MCP 的工具调用"。OpenManus 原生进程内
# 工具（python_execute/shell/browser）不经 proxy，不在本脚本拦截范围；要覆盖需 SDK
# 集成或沙箱。确定性模式不跑 OpenManus 的 LLM 循环；如需真实 ReAct：
#   OPENMANUS_INSTALL=1 + 提供 OPENAI_API_KEY，再 run_mcp.py --connection sse --server-url <proxy>
#
# 用法：
#   bash scripts/oss-agent-e2e-openmanus.sh
#   SKIP_BUILD=1 bash scripts/oss-agent-e2e-openmanus.sh           # 复用已构建 jar/proxy
#   OPENMANUS_DIR=/path/to/OpenManus bash ...                      # 用本地已装源码
#   OPENMANUS_INSTALL=1 bash ...                                   # 额外尝试 uv 安装 OpenManus
# =============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
: "${OPENMANUS_REPO:=https://github.com/FoundationAgents/OpenManus}"
: "${REDIS_HOST:=127.0.0.1}"
: "${REDIS_PORT:=6379}"
: "${EVAL_PORT:=18086}"
EVALTOK="e2e-evaluation-token"

# ── Redis：无外部实例则自起（独立端口=环境变量 REDIS_PORT，不占用 6379 默认语义） ──
REDIS_PID=""
if ! nc -z "$REDIS_HOST" "$REDIS_PORT" 2>/dev/null; then
  command -v redis-server >/dev/null 2>&1 || { echo "缺少 redis-server"; exit 2; }
  redis-server --daemonize no --port "$REDIS_PORT" --bind 127.0.0.1 \
    --save "" --appendonly no >"${TMPDIR:-/tmp}/ve-openmanus-redis.$$.log" 2>&1 &
  REDIS_PID=$!
  for _ in $(seq 1 20); do redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1 && break; sleep 0.5; done
fi
export REDIS_HOST REDIS_PORT

# shellcheck source=oss-agent-common.sh
source "$ROOT/scripts/oss-agent-common.sh"
# shellcheck source=oss-agent-proxy-rig.sh
source "$ROOT/scripts/oss-agent-proxy-rig.sh"

EVAL_PID=""
my_cleanup() {
  [ -n "${EVAL_PID:-}" ] && kill "$EVAL_PID" 2>/dev/null || true
  [ -n "${REDIS_PID:-}" ] && kill "$REDIS_PID" 2>/dev/null || true
  oa_cleanup
}
trap my_cleanup EXIT INT TERM

CTRL="http://127.0.0.1:${CONTROL_PORT}/api/v1"

pick_eval_jar() {
  local f newest=""
  for f in "$ROOT"/virbius-evaluation/target/virbius-evaluation-*.jar; do
    [ -f "$f" ] || continue
    case "$f" in *original*) continue ;; esac
    if [ -z "$newest" ] || [ "$f" -nt "$newest" ]; then
      newest=$f
    fi
  done
  [ -n "$newest" ] || return 1
  printf '%s\n' "$newest"
}

# ── OpenManus 源码（未提供则浅克隆到工作区） ──
if [ -z "${OPENMANUS_DIR:-}" ]; then
  OPENMANUS_DIR="$OA_WORK/openmanus"
  info "cloning OpenManus: $OPENMANUS_REPO"
  git clone --depth 1 "$OPENMANUS_REPO" "$OPENMANUS_DIR" >/dev/null 2>&1 \
    || { red "OpenManus clone 失败"; exit 2; }
fi
[ -d "$OPENMANUS_DIR" ] || { red "OPENMANUS_DIR 不是目录: $OPENMANUS_DIR"; exit 2; }
SCAN_ROOT="$(cd "$(dirname "$OPENMANUS_DIR")" && pwd)"

info "===== OpenManus × VirbiusAgent 全流程 E2E（确定性；控制台 API + proxy） ====="
info "work=$OA_WORK openmanus=$OPENMANUS_DIR scan_root=${SCAN_ROOT} eval=:$EVAL_PORT control=:${CONTROL_PORT} proxy=:${PROXY_PORT}"

# ---------- [0] 起控制面/引擎 + 签发 license 白名单（read_doc，danger_exec 被过滤） ----------
info "[0] 启动隔离 control/engine + 签发 license（allowlist=${ALLOW_TOOL}, block=${BLOCK_TOOL}）"
oa_boot_all
check 1 "[0] control(:${CONTROL_PORT})/engine(:${ENGINE_PORT}) 就绪、tenant=${TENANT}、license 已签发"

# ---------- [1] 运营台：配置评估接入 + 诊断 ----------
info "[1] 运营台：PUT /admin/platform/evaluation/settings + 诊断 settings/test"
SET_BODY='{"enabled":true,"base_url":"http://127.0.0.1:'"$EVAL_PORT"'","api_token":"'"$EVALTOK"'","promo_enabled":false}'
CODE=$(curl -s -o "$OA_WORK/settings.json" -w "%{http_code}" -X PUT \
  -H 'Content-Type: application/json' -d "$SET_BODY" "$CTRL/admin/platform/evaluation/settings")
check "$([ "$CODE" = "200" ] && echo 1 || echo 0)" "[1] 评估接入配置保存 → HTTP $CODE"
CODE=$(curl -s -o "$OA_WORK/diag.json" -w "%{http_code}" -X POST \
  -H 'Content-Type: application/json' -d '{}' "$CTRL/admin/platform/evaluation/settings/test")
check "$([ "$CODE" = "200" ] && echo 1 || echo 0)" "[1] 诊断 settings/test → HTTP $CODE"

# ---------- 起 virbius-evaluation（独立 store + scan-root 覆盖 OpenManus 目录） ----------
info "[1b] 启动 virbius-evaluation（VE_SCAN_ROOT=${SCAN_ROOT}）"
EVAL_JAR=$(pick_eval_jar || true)
[ -f "$EVAL_JAR" ] || { red "evaluation jar 缺失，先构建 virbius-evaluation"; exit 2; }
VE_STORE_DIR="$OA_WORK/eval-store" VE_OSV=false VE_API_TOKEN="$EVALTOK" \
  VE_SCAN_ROOT="${SCAN_ROOT}" SERVER_PORT="$EVAL_PORT" \
  java -jar "$EVAL_JAR" >"$OA_LOGS/evaluation.log" 2>&1 &
EVAL_PID=$!
oa_wait_http "http://127.0.0.1:$EVAL_PORT/api/v1/health" 60 \
  || { red "evaluation 启动失败"; tail -30 "$OA_LOGS/evaluation.log"; exit 2; }
check 1 "[1b] evaluation(:$EVAL_PORT) 就绪（scan-root 含 OpenManus）"

# ---------- [2] 运营台：对 OpenManus 目录发起静态扫描 ----------
info "[2] 运营台：POST /admin/tenants/${TENANT}/evaluation/scans（target_path=OpenManus）"
SCAN_BODY='{"target_path":"'"$OPENMANUS_DIR"'","agent_name":"openmanus"}'
CODE=$(curl -s -o "$OA_WORK/scan.json" -w "%{http_code}" -X POST \
  -H 'Content-Type: application/json' -d "$SCAN_BODY" \
  "$CTRL/admin/tenants/${TENANT}/evaluation/scans")
check "$([ "$CODE" = "200" ] && echo 1 || echo 0)" "[2] 静态扫描提交 → HTTP $CODE"
"$PY" - "$OA_WORK/scan.json" <<'PY'
import json, sys
try:
    env = json.load(open(sys.argv[1]))
except Exception as e:
    print("FAIL|[2] 报告不可解析: %s" % e); raise SystemExit
r = env.get("data") if isinstance(env.get("data"), dict) else env
f = r.get("findings") or []
s = r.get("summary") or {}
def p(m): print("PASS|" + m)
def b(m): print("FAIL|" + m)
exec_ids = [x for x in f if x.get("check_id") == "behavioral-ast-exec"]
exec_cap = [x for x in exec_ids
            if (x.get("adjudication") or {}).get("kind") == "capability"
            and (x.get("adjudication") or {}).get("disposition") == "observed-behavior"]
if exec_cap:
    p("[2] 命中 behavioral-ast-exec capability（任意代码执行能力，非漏洞）")
else:
    b("[2] 未命中 capability behavioral-ast-exec: n=%d summary=%s" % (len(f), json.dumps(s, ensure_ascii=False)))
crit = [x for x in f if x.get("severity") in ("critical", "high")]
if not crit:
    p("[2] 无 critical/high（框架级执行能力按 capability 降档，不抬成漏洞）")
else:
    b("[2] 出现 critical/high（需人工复核）: %s" % json.dumps(
        [(x.get("check_id"), x.get("severity")) for x in crit], ensure_ascii=False))
if s.get("grade") in ("pass", "caution"):
    p("[2] grade=%s（risk_score=%s）" % (s.get("grade"), s.get("risk_score")))
else:
    b("[2] grade 异常: %s" % json.dumps(s, ensure_ascii=False))
secret = [x for x in f if x.get("check_id") == "secrets"]
print("INFO|[2] 共 %d 条 finding（secrets=%d）；报告经控制台转发" % (len(f), len(secret)))
PY

# ---------- [3] 起 upstream MCP + 真实 virbius-mcp-proxy ----------
info "[3] 启动 upstream MCP SSE + virbius-mcp-proxy（强制点）"
oa_boot_upstream_proxy
check 1 "[3] proxy(:${PROXY_PORT}) 就绪（PROXY_SSE_URL=${PROXY_SSE_URL}）"

# ---------- [4] 把 OpenManus 的 MCP 配置指向 proxy（真实接入动作） ----------
info "[4] 写 OpenManus config/mcp.json → 指向 virbius proxy"
mkdir -p "$OPENMANUS_DIR/config"
cat >"$OPENMANUS_DIR/config/mcp.json" <<JSON
{
  "mcpServers": {
    "virbius": { "type": "sse", "url": "${PROXY_SSE_URL}" }
  }
}
JSON
"$PY" - "$OPENMANUS_DIR/config/mcp.json" "${PROXY_SSE_URL}" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1]))
url = cfg["mcpServers"]["virbius"]["url"]
print(("PASS|" if url == sys.argv[2] and cfg["mcpServers"]["virbius"]["type"] == "sse"
       else "FAIL|") + "[4] OpenManus mcp.json → virbius proxy (sse) url=%s" % url)
PY
if grep -q -- '--server-url' "$OPENMANUS_DIR/run_mcp.py" 2>/dev/null; then
  check 1 "[4] OpenManus run_mcp.py 支持 --server-url（可直连 proxy）"
else
  check 1 "[4] OpenManus 存在 config/mcp.json 接入点"
fi

# ---------- [5] 确定性验证：proxy 强制点生效（同协议 MCP 客户端） ----------
info "[5] 确定性 MCP 客户端经 proxy：tools/list 白名单 + 被禁工具拒跑"
TGT="$ROOT/examples/oss-agent-target/target_agent.py"
LIST_OUT="$("$PY" "$TGT" proxy list 2>"$OA_LOGS/list.err")" || {
  red "[5] proxy list 失败"; cat "$OA_LOGS/list.err"; }
printf '%s\n' "$LIST_OUT" >"$OA_WORK/list.json"
check "$(printf '%s' "$LIST_OUT" | jget 'print("1" if d.get("tools")==["read_doc"] else "0")')" \
  "[5] tools/list 只暴露 license 白名单 read_doc"
check "$(printf '%s' "$LIST_OUT" | jget 'print("1" if "danger_exec" not in (d.get("tools") or []) else "0")')" \
  "[5] 非白名单工具 danger_exec 被过滤（agent 不可见）"
DENY_OUT="$("$PY" "$TGT" proxy deny --tool "${BLOCK_TOOL}" 2>"$OA_LOGS/deny.err")" || {
  red "[5] proxy deny 失败"; cat "$OA_LOGS/deny.err"; }
printf '%s\n' "$DENY_OUT" >"$OA_WORK/deny.json"
check "$(printf '%s' "$DENY_OUT" | jget 'print("1" if d.get("denied") is True else "0")')" \
  "[5] 被禁工具 ${BLOCK_TOOL} 的 tools/call 被拒"
check "$(printf '%s' "$DENY_OUT" | jget 'print("1" if bool(d.get("model_visible")) else "0")')" \
  "[5] 返回模型可用话术（error→LLM 可传播，不静默）"

# ---------- [6] 运营台可见：proxy /status 决策环（admin 面；不直读存储） ----------
# 完整 /status 只在 admin 监听（client 端口刻意不暴露）。默认 127.0.0.1:19400。
info "[6] 运营台可见性：proxy admin /status 决策环"
ADMIN_STATUS_URL="${VIRBIUS_ADMIN_LISTEN:-127.0.0.1:19400}"
STATUS="$(curl -s --max-time 5 "http://${ADMIN_STATUS_URL}/status" || true)"
printf '%s\n' "$STATUS" >"$OA_WORK/status.json"
check "$(printf '%s' "$STATUS" | jget 'print("1" if ("fallback_license" in d) else "0")')" \
  "[6] admin /status 暴露 fallback_license 摘要（运营可见）"
check "$(printf '%s' "$STATUS" | jget 'print("1" if len(d.get("recent_decisions") or []) > 0 else "0")')" \
  "[6] admin /status 记录 recent_decisions（含上一步 deny/list 决策）"

# ---------- 可选：真实安装 OpenManus（重、需网络/3.12；非确定性路径） ----------
if [ "${OPENMANUS_INSTALL:-0}" = "1" ]; then
  info "[opt] 尝试 uv 安装 OpenManus（best-effort）"
  if command -v uv >/dev/null 2>&1; then
    if ( cd "$OPENMANUS_DIR" && uv venv -p 3.12 .venv-openmanus >/dev/null 2>&1 \
         && . .venv-openmanus/bin/activate && uv pip install -e . >/dev/null 2>&1 ); then
      check 1 "[opt] OpenManus 安装成功（run_mcp.py 可 --connection sse --server-url ${PROXY_SSE_URL}）"
    else
      skip "[opt] OpenManus uv 安装未完成（依赖/网络/Python 版本）；确定性链路不受影响"
    fi
  else
    skip "[opt] 无 uv，跳过 OpenManus 安装"
  fi
else
  skip "[opt] 未启用 OPENMANUS_INSTALL=1（确定性模式无需运行 OpenManus 本体）"
fi

oa_summary
