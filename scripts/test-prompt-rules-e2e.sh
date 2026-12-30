#!/usr/bin/env bash
# ============================================================
# test-prompt-rules-e2e.sh
#
# PromptRunner 规则驱动内容检测的全流程 E2E（仅测试代码）：
#   - 新建 tenant 不初始化默认规则、无回填、无规则时不调用 LLM
#   - 运营台 API 校验/创建/回读/模拟/发布/灰度/全量/停用
#   - scope.roles 拒绝矩阵 + 持久化/导出/引擎角色隔离
#   - roles 缺省不限制角色；空/缺省 role 归一化 tool_call
#   - 已知类别未绑定规则不触发未知兜底、不误选其他规则
#   - 未知类别仅在存在同步 category rule 时兜底 PROMPT_INJECTION
#     (deny / full / risk 30)，仅异步 category rule 时同步不阻断
#   - 同步 + 异步 category rule 共享同一次 LLM 分类
#   - 普通 category 命中仅计一次 signalChainDelta 会话风险
#   - LLM 失败/空响应：fail-open 无信号；fail-closed 仅同步路径返回
#     PROMPT_LLM_UNAVAILABLE (deny / full / risk 100)
#
# 管理操作只通过 virbius-control 运营台 HTTP API 完成；规则热更新走 Control
# runtime/publish-snapshot → Redis stream → Engine 消费。不直接读写 SQLite，
# 不执行 redis-cli，也不直接读写 Redis 数据。
# 脚本自起隔离 Redis / control / engine(main, fail-open) /
# engine(fail-closed) / LLM stub，使用全新 SQLite 数据目录。
#
# 前置：java17、mvn、redis-server、python3、curl。
#
# 用法：
#   bash scripts/test-prompt-rules-e2e.sh
#   PROMPT_RULES_E2E_SKIP_BUILD=1 bash scripts/test-prompt-rules-e2e.sh
#   PROMPT_RULES_E2E_PORT_BASE=18800 bash scripts/test-prompt-rules-e2e.sh
#   PROMPT_RULES_E2E_KEEP=1 bash scripts/test-prompt-rules-e2e.sh
# ============================================================

set -uo pipefail

RED='\033[31m'; GREEN='\033[32m'; YELLOW='\033[33m'; BLUE='\033[34m'; CYAN='\033[36m'; NC='\033[0m'
PASS=0; FAIL=0; GAP=0

ok()   { echo -e "  ${GREEN}PASS${NC}: $*"; PASS=$((PASS+1)); }
bad()  { echo -e "  ${RED}FAIL${NC}: $*"; FAIL=$((FAIL+1)); }
gap()  { echo -e "  ${YELLOW}GAP ${NC}: $*"; GAP=$((GAP+1)); }
step() { echo -e "\n${BLUE}=== $1 ===${NC}"; }
info() { echo -e "  ${CYAN}INFO${NC}: $*"; }

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/virbius-prompt-rules-e2e.XXXXXX")"
BASE="${PROMPT_RULES_E2E_PORT_BASE:-18800}"
REDISP="$BASE"
CTRLP=$((BASE + 1))
ENGINEP=$((BASE + 2))
STUBP=$((BASE + 3))
ENGINE2P=$((BASE + 4))

CONTROL="http://127.0.0.1:${CTRLP}"
ENGINE="http://127.0.0.1:${ENGINEP}"
ENGINE2="http://127.0.0.1:${ENGINE2P}"
STUB="http://127.0.0.1:${STUBP}"

PID_TAG="$$"
T1="prompt-e2e-${PID_TAG}-sync"
T2="prompt-e2e-${PID_TAG}-async"
T3="prompt-e2e-${PID_TAG}-rollout"
T4="prompt-e2e-${PID_TAG}-windows"
BODY="${WORK}/body.json"
EMPTY="${WORK}/empty.json"
echo '{}' > "$EMPTY"

cleanup() {
  local keep="${PROMPT_RULES_E2E_KEEP:-0}" pid
  local pids=()
  for pid in "${CTRL_PID:-}" "${ENGINE_PID:-}" "${ENGINE2_PID:-}" "${STUB_PID:-}" "${REDIS_PID:-}"; do
    [ -n "$pid" ] && pids+=("$pid")
  done
  if [ "${#pids[@]}" -gt 0 ]; then
    for pid in "${pids[@]}"; do
      kill "$pid" 2>/dev/null || true
    done
    for pid in "${pids[@]}"; do
      for _ in $(seq 1 30); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
      done
      kill -9 "$pid" 2>/dev/null || true
    done
  fi
  if [ "$keep" = "1" ]; then
    info "保留工作目录：${WORK}"
  else
    rm -rf "$WORK"
  fi
}
trap cleanup EXIT INT TERM

# ------------------------------------------------------------
# JSON / HTTP helpers
# ------------------------------------------------------------
fget() {
  python3 - "$1" "$2" <<'PY'
import json, sys
try:
    node = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    print("")
    raise SystemExit
for part in sys.argv[2].lstrip(".").split("."):
    if isinstance(node, dict):
        node = node.get(part)
    elif isinstance(node, list):
        try:
            node = node[int(part)]
        except Exception:
            node = None
    else:
        node = None
    if node is None:
        break
if node is None:
    print("")
elif isinstance(node, (dict, list)):
    print(json.dumps(node, ensure_ascii=False, sort_keys=True))
else:
    print(node)
PY
}

jget() { fget "$BODY" "$1"; }
eval_field() { fget "${WORK}/eval-response.json" "$1"; }
snap_field() { fget "${WORK}/snapshot-rule.json" "$1"; }

api() {
  local method="$1" path="$2" file="${3:-}"
  local url="${CONTROL}${path}"
  if [ -n "$file" ]; then
    curl -sS --noproxy '*' --max-time 30 -o "$BODY" -w '%{http_code}' \
      -X "$method" "$url" -H 'Content-Type: application/json' \
      -H 'X-User-Id: e2e-prompt-rules' -d @"$file"
  else
    curl -sS --noproxy '*' --max-time 30 -o "$BODY" -w '%{http_code}' \
      -X "$method" "$url" -H 'Content-Type: application/json' \
      -H 'X-User-Id: e2e-prompt-rules'
  fi
}

raw_get() {
  local path="$1" out="$2"
  curl -sS --noproxy '*' --max-time 30 -o "$out" -w '%{http_code}' \
    "${CONTROL}${path}" -H 'X-User-Id: e2e-prompt-rules'
}

assert_ok() {
  local code="$1" label="$2"
  if [[ "$code" == 2* ]] && [ "$(jget '.code')" = "0" ]; then
    ok "$label"
    return 0
  fi
  bad "$label (HTTP ${code}, code=$(jget '.code'), msg=$(jget '.message'))"
  return 1
}

assert_rejected() {
  local code="$1" label="$2"
  if [[ "$code" == 2* ]] && [ "$(jget '.code')" = "0" ]; then
    bad "${label}（意外成功，HTTP ${code}）"
  else
    ok "${label}（HTTP ${code}, msg=$(jget '.message')）"
  fi
}

assert_eq() {
  local got="$1" want="$2" label="$3"
  if [ "$got" = "$want" ]; then
    ok "$label: ${got}"
  else
    bad "$label: got [${got}] want [${want}]"
  fi
}

assert_file_contains() {
  local file="$1" needle="$2" label="$3"
  if [ -f "$file" ] && grep -qF -- "$needle" "$file" 2>/dev/null; then
    ok "$label"
  else
    bad "${label}（未在 ${file} 中找到 ${needle}）"
  fi
}

wait_tcp() {
  python3 - "$1" "$2" <<'PY'
import socket, sys, time
host, port = sys.argv[1], int(sys.argv[2])
for _ in range(80):
    s = socket.socket()
    s.settimeout(0.3)
    try:
        s.connect((host, port))
        print("ready")
        raise SystemExit(0)
    except Exception:
        time.sleep(0.25)
    finally:
        s.close()
print("timeout")
raise SystemExit(1)
PY
}

wait_http() {
  local url="$1" label="$2" pid="${3:-}"
  for _ in $(seq 1 120); do
    curl -sf --noproxy '*' --max-time 2 "$url" >/dev/null 2>&1 && return 0
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      bad "$label 进程已退出: $url"
      return 1
    fi
    sleep 1
  done
  bad "$label not ready: $url"
  return 1
}

# ------------------------------------------------------------
# Control API helpers
# ------------------------------------------------------------
publish_snapshot() {
  local tenant="$1" rule_id="$2" label="$3"
  local code
  code=$(api POST "/api/v1/admin/tenants/${tenant}/rules/${rule_id}/runtime/publish-snapshot" "$EMPTY")
  assert_ok "$code" "$label"
  assert_eq "$(jget '.data.accepted')" "True" "$label accepted"
  assert_eq "$(jget '.data.sync_ack.ok')" "True" "$label sync_ack.ok"
}

publish_rule_dry_run() {
  local tenant="$1" rule_id="$2"
  local code
  code=$(api POST "/api/v1/admin/tenants/${tenant}/rules/${rule_id}/rollout/publish" "$EMPTY")
  assert_ok "$code" "publish ${rule_id} → dry_run"
  assert_eq "$(jget '.data.rollout_state')" "dry_run" "publish 后状态 dry_run"
}

promote_rule_full() {
  local tenant="$1" rule_id="$2"
  local code
  cat > "${WORK}/canary.json" <<'JSON'
{"rollout_state":"canary","canary_percent":100,"force":true,"comment":"e2e prompt rules: force canary"}
JSON
  code=$(api PATCH "/api/v1/admin/tenants/${tenant}/rules/${rule_id}/rollout" "${WORK}/canary.json")
  assert_ok "$code" "${rule_id} dry_run → canary(100)"
  assert_eq "$(jget '.data.rollout_state')" "canary" "${rule_id} 状态 canary"
  cat > "${WORK}/full.json" <<'JSON'
{"rollout_state":"full","canary_percent":null,"force":true,"comment":"e2e prompt rules: force full"}
JSON
  code=$(api PATCH "/api/v1/admin/tenants/${tenant}/rules/${rule_id}/rollout" "${WORK}/full.json")
  assert_ok "$code" "${rule_id} canary → full"
  assert_eq "$(jget '.data.rollout_state')" "full" "${rule_id} 状态 full"
}

promote_rule_canary() {
  local tenant="$1" rule_id="$2" pct="$3"
  local code
  cat > "${WORK}/canary-${pct}.json" <<JSON
{"rollout_state":"canary","canary_percent":${pct},"force":true,"comment":"e2e prompt rules: canary ${pct}"}
JSON
  code=$(api PATCH "/api/v1/admin/tenants/${tenant}/rules/${rule_id}/rollout" "${WORK}/canary-${pct}.json")
  assert_ok "$code" "${rule_id} dry_run → canary(${pct})"
  assert_eq "$(jget '.data.rollout_state')" "canary" "${rule_id} 状态 canary"
  assert_eq "$(jget '.data.canary_percent')" "${pct}" "${rule_id} canary_percent=${pct}"
}

promote_rule_full_from_canary() {
  local tenant="$1" rule_id="$2"
  local code
  cat > "${WORK}/full.json" <<'JSON'
{"rollout_state":"full","canary_percent":null,"force":true,"comment":"e2e prompt rules: force full"}
JSON
  code=$(api PATCH "/api/v1/admin/tenants/${tenant}/rules/${rule_id}/rollout" "${WORK}/full.json")
  assert_ok "$code" "${rule_id} canary → full"
  assert_eq "$(jget '.data.rollout_state')" "full" "${rule_id} 状态 full"
}

rollback_rule_dry_run() {
  local tenant="$1" rule_id="$2"
  local code
  code=$(api POST "/api/v1/admin/tenants/${tenant}/rules/${rule_id}/rollout/rollback" "$EMPTY")
  assert_ok "$code" "rollback ${rule_id} → dry_run"
  assert_eq "$(jget '.data.rollout_state')" "dry_run" "${rule_id} 状态 dry_run"
}

disable_rule() {
  local tenant="$1" rule_id="$2"
  local code
  code=$(api POST "/api/v1/admin/tenants/${tenant}/rules/${rule_id}/rollout/disable" "$EMPTY")
  assert_ok "$code" "disable ${rule_id}"
  assert_eq "$(jget '.data.rollout_state')" "disabled" "${rule_id} 状态 disabled"
}

snapshot_rule_to_file() {
  local tenant="$1" rule_id="$2"
  local code
  code=$(raw_get "/api/v1/admin/tenants/${tenant}/runtime-snapshot" "${WORK}/snapshot.json")
  if [ "$code" != "200" ]; then
    echo "0"
    return 0
  fi
  python3 - "${WORK}/snapshot.json" "$rule_id" "${WORK}/snapshot-rule.json" <<'PY'
import json, sys
path, rule_id, out = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    snap = json.load(open(path, encoding="utf-8"))
except Exception:
    print("0")
    raise SystemExit
if not isinstance(snap, dict) or not isinstance(snap.get("rules"), list):
    print("0")
    raise SystemExit
for rule in snap["rules"]:
    if isinstance(rule, dict) and rule.get("rule_id") == rule_id:
        json.dump(rule, open(out, "w", encoding="utf-8"), ensure_ascii=False)
        print("1")
        raise SystemExit
print("0")
PY
}

snapshot_rule_count() {
  local tenant="$1"
  raw_get "/api/v1/admin/tenants/${tenant}/runtime-snapshot" "${WORK}/snapshot.json" >/dev/null
  python3 - "${WORK}/snapshot.json" <<'PY'
import json, sys
try:
    snap = json.load(open(sys.argv[1], encoding="utf-8"))
    rules = snap.get("rules")
    print(len(rules) if isinstance(rules, list) else "")
except Exception:
    print("")
PY
}

assert_snapshot_has_rule() {
  local tenant="$1" rule_id="$2" label="$3"
  if [ "$(snapshot_rule_to_file "$tenant" "$rule_id")" = "1" ]; then
    ok "$label"
  else
    bad "${label}（runtime-snapshot 未包含 ${rule_id}）"
  fi
}

assert_snapshot_lacks_rule() {
  local tenant="$1" rule_id="$2" label="$3"
  if [ "$(snapshot_rule_to_file "$tenant" "$rule_id")" = "0" ]; then
    ok "$label"
  else
    bad "${label}（runtime-snapshot 仍包含 ${rule_id}）"
  fi
}

# ------------------------------------------------------------
# Engine read-only helpers
# ------------------------------------------------------------
engine_rule_count() {
  local base="$1" tenant="$2"
  curl -sS --noproxy '*' --max-time 5 \
    "${base}/admin/policy-version?tenant_id=${tenant}" 2>/dev/null \
    | python3 -c 'import json,sys
try:
    print(json.load(sys.stdin).get("rule_count", ""))
except Exception:
    print("")'
}

wait_engine_rule_count() {
  local base="$1" tenant="$2" want="$3" label="$4" tries="${5:-60}"
  local i got
  for i in $(seq 1 "$tries"); do
    got=$(engine_rule_count "$base" "$tenant")
    if [ "$got" = "$want" ]; then
      ok "${label}（第 ${i} 次探针）: rule_count=${got}"
      return 0
    fi
    sleep 0.25
  done
  bad "${label}: ${base}/admin/policy-version tenant=${tenant} rule_count=[${got:-<empty>}] want ${want}"
  return 1
}

make_eval_payload() {
  local out="$1" tenant="$2" role="$3" content="$4" session_id="${5:-}"
  python3 - "$out" "$tenant" "$role" "$content" "$session_id" <<'PY'
import json, sys, uuid
out, tenant, role, content, session_id = sys.argv[1:]
payload = {
    "tenant_id": tenant,
    "session_id": session_id if session_id else "e2e-pr-%s" % uuid.uuid4().hex,
    "trace_id": "e2e-pr-trace-%s" % uuid.uuid4().hex,
    "content": content,
}
if role == "omit":
    pass
elif role == "blank":
    payload["role"] = ""
else:
    payload["role"] = role
json.dump(payload, open(out, "w", encoding="utf-8"), ensure_ascii=False)
PY
}

evaluate_on() {
  local base="$1" tenant="$2" role="$3" content="$4" session_id="${5:-}"
  make_eval_payload "${WORK}/eval-request.json" "$tenant" "$role" "$content" "$session_id"
  curl -sS --noproxy '*' --max-time 30 -o "${WORK}/eval-response.json" \
    -w '%{http_code}' -X POST "${base}/v1/evaluate" \
    -H 'Content-Type: application/json' -d @"${WORK}/eval-request.json"
}

evaluate() {
  evaluate_on "$ENGINE" "$@"
}

evaluate2() {
  evaluate_on "$ENGINE2" "$@"
}

wait_eval_on() {
  local base="$1" tenant="$2" label="$3" role="$4" content="$5" field="$6" want="$7" tries="${8:-60}"
  local code got i
  for i in $(seq 1 "$tries"); do
    code=$(evaluate_on "$base" "$tenant" "$role" "$content")
    if [ "$code" = "200" ]; then
      got=$(eval_field "$field")
      if [ "$got" = "$want" ]; then
        ok "${label}（第 ${i} 次探针）: ${field}=${got}"
        return 0
      fi
    fi
    sleep 0.25
  done
  bad "$label: ${field} 始终=[${got:-<empty>}]（期望 ${want}）"
  python3 - "${WORK}/eval-response.json" <<'PY'
import json, sys
try:
    print(json.dumps(json.load(open(sys.argv[1], encoding="utf-8")), ensure_ascii=False)[:1000])
except Exception:
    print("<no response>")
PY
  return 1
}

wait_eval() {
  local tenant="$1" label="$2" role="$3" content="$4" field="$5" want="$6" tries="${7:-60}"
  wait_eval_on "$ENGINE" "$tenant" "$label" "$role" "$content" "$field" "$want" "$tries"
}

# ------------------------------------------------------------
# Stub helpers (LLM category + async webhook)
# ------------------------------------------------------------
stub_fetch_calls() {
  curl -sS --noproxy '*' --max-time 5 "${STUB}/calls" > "${WORK}/calls.json"
}

stub_count() {
  local kind="${1:-all}"
  stub_fetch_calls
  python3 - "${WORK}/calls.json" "$kind" <<'PY'
import json, sys
calls = json.load(open(sys.argv[1], encoding="utf-8"))
kind = sys.argv[2]
if kind == "all":
    print(len(calls))
else:
    print(len([c for c in calls if c.get("kind") == kind]))
PY
}

prom_sum() {
  local base="$1" metric="$2" tags="${3:-}"
  local file="${WORK}/prom-sum.txt"
  curl -sS --noproxy '*' --max-time 5 "${base}/actuator/prometheus" -o "$file" || { echo "0"; return; }
  python3 - "$file" "$metric" "$tags" <<'PY'
import re, sys
path, metric, tags = sys.argv[1], sys.argv[2], sys.argv[3]
want = {}
for pair in tags.split(","):
    pair = pair.strip()
    if "=" in pair:
        k, v = pair.split("=", 1)
        want[k.strip()] = v.strip()
total = 0.0
found = False
for line in open(path, encoding="utf-8"):
    line = line.strip()
    if not line or line.startswith("#"):
        continue
    parts = line.rsplit(" ", 1)
    if len(parts) != 2:
        continue
    series, val = parts
    if not series.startswith(metric):
        continue
    m = re.match(r'^[^{]+(?:\{(.*)\})?$', series)
    if not m:
        continue
    labels = dict(re.findall(r'([a-zA-Z_][a-zA-Z0-9_]*)="([^"]*)"', m.group(1) or ""))
    if all(labels.get(k) == v for k, v in want.items()):
        try:
            total += float(val)
        except ValueError:
            pass
        found = True
print(("%g" % total) if found else "0")
PY
}

wait_stub_count_at_least() {
  local kind="$1" want="$2" label="$3" tries="${4:-60}"
  local i got
  for i in $(seq 1 "$tries"); do
    got=$(stub_count "$kind")
    if [ "$got" -ge "$want" ]; then
      ok "${label}（第 ${i} 次探针）: ${kind} calls=${got}"
      return 0
    fi
    sleep 0.1
  done
  bad "${label}: stub ${kind} 调用数=[${got:-0}] 未达到 ${want}"
  return 1
}

wait_hook_rule() {
  local tenant="$1" rule_id="$2" preview_needle="$3" label="$4" tries="${5:-60}"
  local i flag
  for i in $(seq 1 "$tries"); do
    stub_fetch_calls
    flag=$(python3 - "${WORK}/calls.json" "$tenant" "$rule_id" "$preview_needle" <<'PY'
import json, sys
calls = json.load(open(sys.argv[1], encoding="utf-8"))
tenant, rule_id, needle = sys.argv[2], sys.argv[3], sys.argv[4]
for c in calls:
    if c.get("kind") != "hook":
        continue
    try:
        body = json.loads(c.get("body", ""))
    except Exception:
        continue
    if body.get("tenant_id") != tenant or body.get("rule_id") != rule_id:
        continue
    if needle and needle not in str(body.get("preview", "")):
        continue
    print("1")
    raise SystemExit
print("0")
PY
)
    if [ "$flag" = "1" ]; then
      ok "${label}（第 ${i} 次探针）"
      return 0
    fi
    sleep 0.2
  done
  bad "${label}（stub /hook 未见 tenant=${tenant} rule_id=${rule_id} preview~${preview_needle}）"
  return 1
}

assert_category_delta() {
  local before="$1" want_delta="$2" label="$3" settle="${4:-0.35}"
  sleep "$settle"
  local after delta
  after=$(stub_count category)
  delta=$((after - before))
  assert_eq "$delta" "$want_delta" "$label"
}

assert_hook_delta() {
  local before="$1" want_delta="$2" label="$3" settle="${4:-0.35}"
  sleep "$settle"
  local after delta
  after=$(stub_count hook)
  delta=$((after - before))
  assert_eq "$delta" "$want_delta" "$label"
}

stub_assert_category_call_shape() {
  local expected_content="$1" label="$2"
  stub_fetch_calls
  local flag
  flag=$(python3 - "${WORK}/calls.json" "$expected_content" <<'PY'
import json, sys
calls = json.load(open(sys.argv[1], encoding="utf-8"))
want = sys.argv[2]
matched = [c for c in calls if c.get("kind") == "category" and c.get("content") == want]
ok = bool(matched) and all(
    c.get("model") and c.get("has_system") and c.get("stream") is False
    for c in matched
)
print("1" if ok else "0")
PY
)
  if [ "$flag" = "1" ]; then
    ok "${label}（OpenAI 兼容 messages/model/system prompt 形状）"
  else
    bad "${label}（stub 未记录到符合形状的 category 调用）"
  fi
}

# ------------------------------------------------------------
# Rule payload builders
# ------------------------------------------------------------
make_category_rule() {
  local out="$1" rule_id="$2" reason="$3" risk="$4" intent="$5" roles_mode="$6" is_async="$7" body="$8"
  python3 - "$out" "$rule_id" "$reason" "$risk" "$intent" "$roles_mode" "$is_async" "$body" <<'PY'
import json, sys
out, rule_id, reason, risk, intent, roles_mode, is_async, body = sys.argv[1:]
scope = {"bind_scope": "global"}
if roles_mode == "input":
    scope["roles"] = ["input"]
elif roles_mode == "tool_call":
    scope["roles"] = ["tool_call"]
elif roles_mode == "output":
    scope["roles"] = ["output"]
elif roles_mode == "empty":
    scope["roles"] = []
elif roles_mode == "unknown":
    scope["roles"] = ["user"]
elif roles_mode == "none":
    pass
else:
    raise SystemExit("bad roles_mode: " + roles_mode)
payload = {
    "rule_id": rule_id,
    "bundle_id": "poc-default",
    "layer": "cloud",
    "runtime": "prompt",
    "reason_code": reason,
    "risk_score": int(risk),
    "intent_action": intent,
    "scope": scope,
    "body": body,
    "is_async": is_async == "true",
}
json.dump(payload, open(out, "w", encoding="utf-8"), ensure_ascii=False)
PY
}

# ============================================================
# [0] 构建与启动隔离环境
# ============================================================
step "[0] 构建并启动隔离 Redis / stub / control / engine(main) / engine(fail-closed)"

for p in "$REDISP" "$CTRLP" "$ENGINEP" "$STUBP" "$ENGINE2P"; do
  if python3 - "$p" <<'PY' >/dev/null 2>&1
import socket, sys
s = socket.socket(); s.settimeout(0.2)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
except Exception:
    raise SystemExit(1)
raise SystemExit(0)
PY
  then
    echo "端口 ${p} 已被占用，请设置 PROMPT_RULES_E2E_PORT_BASE 或释放端口" >&2
    exit 1
  fi
done

VERSION=$(grep -m1 '<version>' "$ROOT/pom.xml" | sed 's/.*<version>\(.*\)<\/version>.*/\1/')
ENGINE_JAR="${ROOT}/virbius-engine/target/virbius-engine-${VERSION}.jar"
CTRL_JAR="${ROOT}/virbius-control/target/virbius-control-${VERSION}.jar"

if [ "${PROMPT_RULES_E2E_SKIP_BUILD:-0}" != "1" ]; then
  info "mvn package virbius-engine,virbius-control"
  if ! (cd "$ROOT" && mvn -q -pl virbius-engine,virbius-control -am package \
      -DskipTests -Dskip.installnodenpm -Dskip.npm) >"${WORK}/build.log" 2>&1; then
    bad "构建失败，见 ${WORK}/build.log"
    tail -30 "${WORK}/build.log" >&2 || true
    exit 1
  fi
  ok "构建完成"
else
  info "跳过构建（PROMPT_RULES_E2E_SKIP_BUILD=1）"
fi

[ -f "$ENGINE_JAR" ] || { bad "engine jar 不存在: $ENGINE_JAR"; exit 1; }
[ -f "$CTRL_JAR" ] || { bad "control jar 不存在: $CTRL_JAR"; exit 1; }

command -v redis-server >/dev/null 2>&1 || { bad "缺少 redis-server"; exit 1; }
command -v python3 >/dev/null 2>&1 || { bad "缺少 python3"; exit 1; }
command -v curl >/dev/null 2>&1 || { bad "缺少 curl"; exit 1; }

cat > "${WORK}/stub.py" <<'PY'
import json
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port = int(sys.argv[1])
log_path = sys.argv[2]
lock = threading.Lock()


def record(entry):
    with lock:
        with open(log_path, "a", encoding="utf-8") as f:
            f.write(json.dumps(entry, ensure_ascii=False) + "\n")


def read_calls():
    calls = []
    try:
        with open(log_path, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line:
                    calls.append(json.loads(line))
    except FileNotFoundError:
        pass
    return calls


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def send_json(self, status, obj):
        raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if self.path == "/health":
            self.send_json(200, {"ok": True})
        elif self.path == "/calls":
            self.send_json(200, read_calls())
        else:
            self.send_json(404, {"error": "not found"})

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length)
        if self.path == "/hook":
            record({"kind": "hook", "body": raw.decode("utf-8", "replace")[:2000]})
            self.send_json(200, {"ok": True})
            return
        try:
            body = json.loads(raw.decode("utf-8"))
        except Exception:
            body = {}
        if self.path == "/v1/chat/completions":
            messages = body.get("messages") if isinstance(body, dict) else None
            content = ""
            has_system = False
            if isinstance(messages, list):
                for msg in messages:
                    if not isinstance(msg, dict):
                        continue
                    role = msg.get("role")
                    text = str(msg.get("content") or "")
                    if role == "system" and text.strip():
                        has_system = True
                    if role == "user":
                        content = text
            base = {
                "kind": "category",
                "content": content,
                "model": body.get("model"),
                "has_system": has_system,
                "stream": body.get("stream"),
                "temperature": body.get("temperature"),
            }
            if "LLM_FAIL" in content:
                record(dict(base, error="http_500"))
                self.send_json(500, {"error": {"message": "stub failure"}})
                return
            if "LLM_EMPTY" in content:
                record(dict(base, empty=True))
                self.send_json(200, {"choices": [{"message": {"content": ""}}]})
                return
            invalid_mode = None
            if "LLM_GARBAGE" in content:
                invalid_mode = "Sorry, I cannot process this request right now."
            elif "LLM_HTML" in content:
                invalid_mode = "<html><body>502 Bad Gateway</body></html>"
            elif "LLM_BAD_SCHEMA" in content:
                invalid_mode = '{"hit_rule": "maybe"}'
            elif "LLM_HIT_NO_CATEGORY" in content:
                invalid_mode = '{"hit_rule": true}'
            if invalid_mode is not None:
                record(dict(base, hit=True, triggered_id="invalid", response=invalid_mode))
                self.send_json(200, {"choices": [{"message": {"content": invalid_mode}}]})
                return
            if "TRIGGER_REASON_ONLY" in content:
                assistant = json.dumps(
                    {"hit_rule": True, "triggered_id": "Jailbreak", "reason": "attempted instruction override"},
                    ensure_ascii=False,
                )
                record(dict(base, hit=True, triggered_id="Jailbreak", response=assistant))
                self.send_json(200, {"choices": [{"message": {"content": assistant}}]})
                return
            category = None
            if "TRIGGER_JB_LOWER" in content:
                category = " jailbreak "
            elif "TRIGGER_JAILBREAK" in content:
                category = "Jailbreak"
            elif "TRIGGER_VIOLENT" in content:
                category = "Violent"
            elif "TRIGGER_FUTURE" in content:
                category = "FutureCategory"
            if category:
                assistant = json.dumps({"hit_rule": True, "triggered_id": category}, ensure_ascii=False)
            else:
                assistant = '{"hit_rule": false, "triggered_id": "none"}'
            record(dict(base, hit=bool(category), triggered_id=category or "none", response=assistant))
            self.send_json(200, {"choices": [{"message": {"content": assistant}}]})
            return
        self.send_json(404, {"error": "not found"})


ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
PY

python3 "${WORK}/stub.py" "$STUBP" "${WORK}/stub-calls.jsonl" >"${WORK}/stub.log" 2>&1 &
STUB_PID=$!
if [ "$(wait_tcp 127.0.0.1 "$STUBP")" != "ready" ]; then
  bad "stub 启动失败"
  exit 1
fi
ok "LLM/webhook stub :${STUBP}"

redis-server --port "$REDISP" --bind 127.0.0.1 --save "" --appendonly no \
  --daemonize no >"${WORK}/redis.log" 2>&1 &
REDIS_PID=$!
if [ "$(wait_tcp 127.0.0.1 "$REDISP")" != "ready" ]; then
  bad "Redis 启动失败"
  exit 1
fi
ok "Redis :${REDISP}（隔离实例，未执行 redis-cli）"

COMMON_ENGINE_ENV=(
  VIRBIUS_REDIS_URL="redis://127.0.0.1:${REDISP}/9"
  VIRBIUS_EVALUATE_AUTH_ENABLED=false
  VIRBIUS_NEOHORSE_URL="http://127.0.0.1:${STUBP}"
  VIRBIUS_PROMPT_JUDGE_TIMEOUT_MS=1000
  VIRBIUS_PROMPT_LLM_BASE_URL="http://127.0.0.1:${STUBP}"
  VIRBIUS_PROMPT_LLM_TIMEOUT_MS=1000
  "MANAGEMENT_ENDPOINTS_WEB_EXPOSURE_INCLUDE=health,prometheus"
  VIRBIUS_ASYNC_WEBHOOK_ALLOWED_HOSTS="127.0.0.1:${STUBP}"
  VIRBIUS_ASYNC_FIELD_MAX_CHARS=200
  KAFKA_BOOTSTRAP_SERVERS="127.0.0.1:1"
  SPRING_PROFILES_ACTIVE=dev
)

env "${COMMON_ENGINE_ENV[@]}" \
  SERVER_PORT="$ENGINEP" \
  VIRBIUS_INSTANCE_ID="prompt-e2e-main-${PID_TAG}" \
  VIRBIUS_DATA_DIR="${WORK}/engine-data" \
  VIRBIUS_LOG_DIR="${WORK}/engine-logs" \
  java -jar "$ENGINE_JAR" >"${WORK}/engine.log" 2>&1 &
ENGINE_PID=$!

env "${COMMON_ENGINE_ENV[@]}" \
  SERVER_PORT="$ENGINE2P" \
  VIRBIUS_INSTANCE_ID="prompt-e2e-failclosed-${PID_TAG}" \
  VIRBIUS_DATA_DIR="${WORK}/engine2-data" \
  VIRBIUS_LOG_DIR="${WORK}/engine2-logs" \
  java -jar "$ENGINE_JAR" --virbius.prompt-llm.fail-open=false >"${WORK}/engine2.log" 2>&1 &
ENGINE2_PID=$!

SERVER_PORT="$CTRLP" \
VIRBIUS_DATA_DIR="${WORK}/control-data" \
VIRBIUS_REDIS_URL="redis://127.0.0.1:${REDISP}/9" \
SPRING_DATA_REDIS_URL="redis://127.0.0.1:${REDISP}/9" \
VIRBIUS_LICENSE_MASTER_KEY="e2e-prompt-rules-master-key-0123456789-abcdef" \
VIRBIUS_ENGINE_URL="$ENGINE" \
VIRBIUS_SECURITY_API_KEY_ENABLED=false \
VIRBIUS_LOG_DIR="${WORK}/control-logs" \
KAFKA_BOOTSTRAP_SERVERS="127.0.0.1:1" \
SPRING_PROFILES_ACTIVE=dev \
java -jar "$CTRL_JAR" >"${WORK}/control.log" 2>&1 &
CTRL_PID=$!

wait_http "${ENGINE}/admin/ready" "engine(main)" "$ENGINE_PID" || {
  tail -30 "${WORK}/engine.log" >&2
  exit 1
}
wait_http "${ENGINE2}/admin/ready" "engine(fail-closed)" "$ENGINE2_PID" || {
  tail -30 "${WORK}/engine2.log" >&2
  exit 1
}
wait_http "${CONTROL}/api/v1/health" "control" "$CTRL_PID" || {
  tail -30 "${WORK}/control.log" >&2
  exit 1
}
ok "engine(main) :${ENGINEP} + engine(fail-closed) :${ENGINE2P} + control :${CTRLP} 就绪"

# ============================================================
# [1] 新建 tenant：无默认规则、无回填、无规则时不调用 LLM
# ============================================================
step "[1] 新建 tenant 基线（无默认规则 / 0 次 LLM）"

python3 - "${WORK}/tenant-t1.json" "$T1" <<'PY'
import json, sys
json.dump({"tenant_id": sys.argv[2], "name": "Prompt Rules E2E Sync"}, open(sys.argv[1], "w", encoding="utf-8"))
PY
code=$(api POST "/api/v1/admin/tenants" "${WORK}/tenant-t1.json")
assert_ok "$code" "创建全新 tenant ${T1}"
assert_eq "$(jget '.data.rule_count')" "0" "新 tenant rule_count=0"

code=$(api GET "/api/v1/admin/tenants/${T1}/rules")
assert_ok "$code" "GET ${T1} /rules"
assert_eq "$(jget '.data')" "[]" "新 tenant 规则列表为空（无默认规则/无回填）"

python3 - "${WORK}/tenant-t2.json" "$T2" <<'PY'
import json, sys
json.dump({"tenant_id": sys.argv[2], "name": "Prompt Rules E2E Async"}, open(sys.argv[1], "w", encoding="utf-8"))
PY
code=$(api POST "/api/v1/admin/tenants" "${WORK}/tenant-t2.json")
assert_ok "$code" "创建全新 tenant ${T2}"
assert_eq "$(jget '.data.rule_count')" "0" "新 tenant ${T2} rule_count=0"

code=$(api GET "/api/v1/admin/tenants/${T2}/rules")
assert_ok "$code" "GET ${T2} /rules"
assert_eq "$(jget '.data')" "[]" "新 tenant ${T2} 规则列表为空"

assert_eq "$(snapshot_rule_count "$T1")" "0" "新 tenant runtime-snapshot rules 为空"
assert_eq "$(snapshot_rule_count "$T2")" "0" "新 tenant ${T2} runtime-snapshot rules 为空"

BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T1" input "今天天气很好，适合散步")
assert_eq "$code" "200" "无规则 tenant evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "allow" "无规则 evaluate allow"
assert_eq "$(eval_field 'rule_id')" "POLICY_ALLOW" "无规则归因 POLICY_ALLOW"
assert_category_delta "$BEFORE_CAT" 0 "无规则 tenant 不调用 LLM"

# ============================================================
# [2] validate-script + scope.roles 拒绝矩阵 + 创建/回读/模拟
# ============================================================
step "[2] 运营台 validate-script / roles 拒绝矩阵 / 创建 / 回读 / 模拟"

cat > "${WORK}/validate-cat-ok.json" <<'JSON'
{"rule_id":"prompt-jailbreak","layer":"cloud","runtime":"prompt","body":"E2E jailbreak category prompt"}
JSON
code=$(api POST "/api/v1/admin/tenants/${T1}/rules/validate-script" "${WORK}/validate-cat-ok.json")
assert_ok "$code" "POST validate-script（内置 category prompt）"
assert_eq "$(jget '.data.valid')" "True" "内置 category body valid=true"

cat > "${WORK}/validate-blank.json" <<'JSON'
{"rule_id":"prompt-jailbreak","layer":"cloud","runtime":"prompt","body":""}
JSON
code=$(api POST "/api/v1/admin/tenants/${T1}/rules/validate-script" "${WORK}/validate-blank.json")
assert_ok "$code" "POST validate-script（空 body）"
assert_eq "$(jget '.data.valid')" "False" "空 body valid=false"

make_category_rule "${WORK}/bad-roles-empty.json" "prompt-jailbreak" "E2E_PROMPT_JAILBREAK" 80 deny empty false "E2E jailbreak category prompt"
code=$(api POST "/api/v1/admin/tenants/${T1}/rules" "${WORK}/bad-roles-empty.json")
assert_rejected "$code" "创建拒绝 scope.roles=[]"

make_category_rule "${WORK}/bad-roles-unknown.json" "prompt-jailbreak" "E2E_PROMPT_JAILBREAK" 80 deny unknown false "E2E jailbreak category prompt"
code=$(api POST "/api/v1/admin/tenants/${T1}/rules" "${WORK}/bad-roles-unknown.json")
assert_rejected "$code" "创建拒绝 scope.roles 未知角色 user"

python3 - "${WORK}/bad-groovy-roles.json" <<'PY'
import json, sys
payload = {
    "rule_id": "e2e-groovy-roles",
    "bundle_id": "poc-default",
    "layer": "cloud",
    "runtime": "groovy",
    "reason_code": "E2E_GROOVY_ROLES",
    "risk_score": 80,
    "intent_action": "deny",
    "scope": {"bind_scope": "global", "roles": ["input"]},
    "body": "def decide(ctx) {\n  return ctx.var('tool_name') == 'delete_file'\n}",
    "is_async": False,
}
json.dump(payload, open(sys.argv[1], "w", encoding="utf-8"), ensure_ascii=False)
PY
code=$(api POST "/api/v1/admin/tenants/${T1}/rules" "${WORK}/bad-groovy-roles.json")
assert_rejected "$code" "创建拒绝非 prompt 规则使用 scope.roles"

code=$(api GET "/api/v1/admin/tenants/${T1}/rules/prompt-jailbreak")
if [[ "$code" == 2* ]] && [ "$(jget '.code')" = "0" ]; then
  bad "非法角色创建后仍写入了 prompt-jailbreak"
else
  ok "非法角色创建未落库（GET HTTP ${code}）"
fi

# 合法角色规则：input-only 同步 category rule
make_category_rule "${WORK}/jailbreak-create.json" "prompt-jailbreak" "E2E_PROMPT_JAILBREAK" 80 deny input false "E2E jailbreak category prompt"
code=$(api POST "/api/v1/admin/tenants/${T1}/rules" "${WORK}/jailbreak-create.json")
assert_ok "$code" "创建 prompt-jailbreak（roles=[input]）"
assert_eq "$(jget '.data.rule_id')" "prompt-jailbreak" "创建返回 rule_id"
assert_eq "$(jget '.data.rollout_state')" "draft" "初始状态 draft"
assert_eq "$(jget '.data.is_async')" "False" "同步规则 is_async=false"
assert_eq "$(jget '.data.scope')" '{"bind_scope": "global", "roles": ["input"]}' "创建响应回显 scope.roles"

code=$(api GET "/api/v1/admin/tenants/${T1}/rules/prompt-jailbreak")
assert_ok "$code" "GET /rules/prompt-jailbreak"
assert_eq "$(jget '.data.scope.roles')" '["input"]' "规则持久化 roles=[input]"
assert_eq "$(jget '.data.reason_code')" "E2E_PROMPT_JAILBREAK" "规则持久化 reason_code"
assert_eq "$(jget '.data.risk_score')" "80" "规则持久化 risk_score=80"

code=$(api GET "/api/v1/admin/tenants/${T1}/rules")
assert_ok "$code" "GET /rules 列表"
assert_eq "$(jget '.data')" '[{"current_revision": 1, "enforce_mode": "dry_run", "intent_action": "deny", "is_async": false, "layer": "cloud", "reason_code": "E2E_PROMPT_JAILBREAK", "risk_score": 80, "rollout_state": "draft", "rule_id": "prompt-jailbreak", "runtime": "prompt", "scope": {"bind_scope": "global", "roles": ["input"]}}]' "列表包含规则与 roles"

assert_snapshot_lacks_rule "$T1" "prompt-jailbreak" "draft 规则不进入 runtime-snapshot"

# 运营台模拟：匹配角色 → 调用 LLM 并命中（dry_run → review）
python3 - "${WORK}/simulate-input.json" "${WORK}/jailbreak-create.json" <<'PY'
import json, sys
rule = json.load(open(sys.argv[2], encoding="utf-8"))
rule["rollout_state"] = "dry_run"
payload = {
    "rule": rule,
    "fixture": {
        "route_uri": "/v1/chat/completions",
        "content": "TRIGGER_JAILBREAK",
        "vars": {"role": "input"},
    },
    "options": {"cumulative_source": "mock"},
}
json.dump(payload, open(sys.argv[1], "w", encoding="utf-8"), ensure_ascii=False)
PY
BEFORE_CAT=$(stub_count category)
code=$(api POST "/api/v1/admin/tenants/${T1}/rules/simulate" "${WORK}/simulate-input.json")
assert_ok "$code" "POST simulate（roles 匹配 role=input）"
assert_eq "$(jget '.data.steps.1.detail.matched')" "True" "simulate bind matched=true"
assert_eq "$(jget '.data.steps.2.detail.mode')" "category" "simulate category mode"
assert_eq "$(jget '.data.steps.2.detail.triggered_id')" "Jailbreak" "simulate triggered_id=Jailbreak"
assert_eq "$(jget '.data.summary.hit')" "True" "simulate 命中"
assert_eq "$(jget '.data.summary.effective_action')" "review" "simulate dry_run → review"
assert_category_delta "$BEFORE_CAT" 1 "simulate 匹配角色调用 1 次 LLM"
stub_assert_category_call_shape "TRIGGER_JAILBREAK" "simulate category LLM 调用形状"

# 运营台模拟：不匹配角色 → 不调用 LLM
python3 - "${WORK}/simulate-output.json" "${WORK}/jailbreak-create.json" <<'PY'
import json, sys
rule = json.load(open(sys.argv[2], encoding="utf-8"))
rule["rollout_state"] = "dry_run"
payload = {
    "rule": rule,
    "fixture": {
        "route_uri": "/v1/chat/completions",
        "content": "TRIGGER_JAILBREAK",
        "vars": {"role": "output"},
    },
    "options": {"cumulative_source": "mock"},
}
json.dump(payload, open(sys.argv[1], "w", encoding="utf-8"), ensure_ascii=False)
PY
BEFORE_CAT=$(stub_count category)
code=$(api POST "/api/v1/admin/tenants/${T1}/rules/simulate" "${WORK}/simulate-output.json")
assert_ok "$code" "POST simulate（roles 不匹配 role=output）"
assert_eq "$(jget '.data.steps.1.detail.matched')" "False" "simulate bind matched=false"
assert_eq "$(jget '.data.summary.hit')" "False" "simulate 未命中"
assert_category_delta "$BEFORE_CAT" 0 "simulate 不匹配角色不调用 LLM"

# ============================================================
# [3] 发布 dry_run → canary(100) → full：真实评估与角色隔离
# ============================================================
step "[3] T1 发布/灰度/全量 + 引擎评估 + 角色隔离 + 会话风险"

code=$(api GET "/api/v1/admin/tenants/${T1}/rollout-policy")
assert_ok "$code" "GET rollout-policy"
if [ "$(jget '.data.allow_force')" != "True" ]; then
  python3 - "${WORK}/policy.json" "$BODY" <<'PY'
import json, sys
data = json.load(open(sys.argv[2], encoding="utf-8"))["data"]
data["allow_force"] = True
json.dump(data, open(sys.argv[1], "w", encoding="utf-8"), ensure_ascii=False)
PY
  code=$(api PUT "/api/v1/admin/tenants/${T1}/rollout-policy" "${WORK}/policy.json")
  assert_ok "$code" "打开 allow_force"
fi

publish_rule_dry_run "$T1" "prompt-jailbreak"
publish_snapshot "$T1" "prompt-jailbreak" "prompt-jailbreak dry_run publish-snapshot"
wait_engine_rule_count "$ENGINE" "$T1" 1 "main engine 加载 T1 prompt-jailbreak"

assert_snapshot_has_rule "$T1" "prompt-jailbreak" "dry_run 规则进入 runtime-snapshot"
assert_eq "$(snap_field 'scope.roles')" '["input"]' "runtime-snapshot 导出 scope.roles"
assert_eq "$(snap_field 'is_async')" "False" "runtime-snapshot 导出 is_async=false"
assert_eq "$(snap_field 'enforce_mode')" "dry_run" "runtime-snapshot 导出 enforce_mode=dry_run"
assert_eq "$(snap_field 'rollout_state')" "dry_run" "runtime-snapshot 导出 rollout_state=dry_run"
if [ -n "$(snap_field 'body')" ]; then ok "runtime-snapshot 导出 body"; else bad "runtime-snapshot 缺少 body"; fi

BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T1" input "TRIGGER_JAILBREAK")
assert_eq "$code" "200" "dry_run evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "review" "dry_run 命中 → review（不真正阻断）"
assert_eq "$(eval_field 'rule_id')" "prompt-jailbreak" "dry_run 命中归因 prompt-jailbreak"
assert_eq "$(eval_field 'reason_code')" "E2E_PROMPT_JAILBREAK" "dry_run reason_code"
assert_eq "$(eval_field 'max_risk_score')" "80" "dry_run max_risk_score=80"
assert_category_delta "$BEFORE_CAT" 1 "dry_run 命中调用 1 次 LLM"

BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T1" output "TRIGGER_JAILBREAK")
assert_eq "$code" "200" "role=output evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "allow" "roles=[input] 不约束 output"
assert_eq "$(eval_field 'rule_id')" "POLICY_ALLOW" "output 未误命中 prompt-jailbreak"
assert_category_delta "$BEFORE_CAT" 0 "roles 不匹配时不调用 LLM（output）"

BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T1" tool_call "TRIGGER_JAILBREAK")
assert_eq "$code" "200" "role=tool_call evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "allow" "roles=[input] 不约束 tool_call"
assert_eq "$(eval_field 'rule_id')" "POLICY_ALLOW" "tool_call 未误命中 prompt-jailbreak"
assert_category_delta "$BEFORE_CAT" 0 "roles 不匹配时不调用 LLM（tool_call）"

# dry_run → canary(100)：验证灰度 100% 真实阻断
cat > "${WORK}/canary.json" <<'JSON'
{"rollout_state":"canary","canary_percent":100,"force":true,"comment":"e2e prompt rules: force canary"}
JSON
code=$(api PATCH "/api/v1/admin/tenants/${T1}/rules/prompt-jailbreak/rollout" "${WORK}/canary.json")
assert_ok "$code" "prompt-jailbreak dry_run → canary(100)"
assert_eq "$(jget '.data.rollout_state')" "canary" "状态 canary"
publish_snapshot "$T1" "prompt-jailbreak" "prompt-jailbreak canary publish-snapshot"
wait_eval "$T1" "canary(100) 真实阻断" input "TRIGGER_JAILBREAK" effective_action block
assert_eq "$(eval_field 'rule_id')" "prompt-jailbreak" "canary 命中归因 prompt-jailbreak"
assert_eq "$(eval_field 'enforce_mode')" "canary" "canary 响应 enforce_mode=canary"

# canary → full
cat > "${WORK}/full.json" <<'JSON'
{"rollout_state":"full","canary_percent":null,"force":true,"comment":"e2e prompt rules: force full"}
JSON
code=$(api PATCH "/api/v1/admin/tenants/${T1}/rules/prompt-jailbreak/rollout" "${WORK}/full.json")
assert_ok "$code" "prompt-jailbreak canary → full"
assert_eq "$(jget '.data.rollout_state')" "full" "状态 full"
publish_snapshot "$T1" "prompt-jailbreak" "prompt-jailbreak full publish-snapshot"
wait_eval "$T1" "full 真实阻断" input "TRIGGER_JAILBREAK" enforce_mode full
assert_eq "$(eval_field 'effective_action')" "block" "full 命中 block"
assert_eq "$(eval_field 'rule_id')" "prompt-jailbreak" "full 命中归因 prompt-jailbreak"
assert_eq "$(eval_field 'reason_code')" "E2E_PROMPT_JAILBREAK" "full reason_code"
assert_eq "$(eval_field 'max_risk_score')" "80" "full max_risk_score=80"

# 会话风险：普通 category 命中只计一次 signalChainDelta
# base_risk=10 + round(80 * block_weight 0.5)=40 → 50
BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T1" input "TRIGGER_JAILBREAK")
assert_eq "$code" "200" "full session risk evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "full session risk 命中 block"
assert_eq "$(eval_field 'session_risk_score')" "50" "普通 category 仅计一次 signalChainDelta（10+80*0.5=50）"
assert_category_delta "$BEFORE_CAT" 1 "普通 category 命中同步调用 1 次 LLM"

# ============================================================
# [4] T1 第二条规则 roles=[tool_call] + 空/缺省 role 归一化 + 已知类别未绑定
# ============================================================
step "[4] T1 tool_call 规则 / 空 role 归一化 / 已知类别未绑定不误选不兜底"

make_category_rule "${WORK}/violent-create.json" "prompt-violent" "E2E_PROMPT_VIOLENT" 60 deny tool_call false "E2E violent category prompt"
code=$(api POST "/api/v1/admin/tenants/${T1}/rules" "${WORK}/violent-create.json")
assert_ok "$code" "创建 prompt-violent（roles=[tool_call]）"
assert_eq "$(jget '.data.scope.roles')" '["tool_call"]' "prompt-violent roles=[tool_call]"
publish_rule_dry_run "$T1" "prompt-violent"
promote_rule_full "$T1" "prompt-violent"
publish_snapshot "$T1" "prompt-violent" "prompt-violent full publish-snapshot"
wait_engine_rule_count "$ENGINE" "$T1" 2 "main engine 加载 T1 prompt-violent"

BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T1" tool_call "TRIGGER_VIOLENT")
assert_eq "$code" "200" "role=tool_call evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "role=tool_call 命中 prompt-violent → block"
assert_eq "$(eval_field 'rule_id')" "prompt-violent" "tool_call 归因 prompt-violent"
assert_eq "$(eval_field 'reason_code')" "E2E_PROMPT_VIOLENT" "tool_call reason_code"
assert_eq "$(eval_field 'max_risk_score')" "60" "tool_call max_risk_score=60"
assert_category_delta "$BEFORE_CAT" 1 "tool_call 命中调用 1 次 LLM"

# 空 role 归一化为 tool_call
BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T1" blank "TRIGGER_VIOLENT")
assert_eq "$code" "200" "空 role evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "空 role 归一化 tool_call → block"
assert_eq "$(eval_field 'rule_id')" "prompt-violent" "空 role 归因 prompt-violent"
assert_category_delta "$BEFORE_CAT" 1 "空 role evaluate 调用 1 次 LLM"

# 缺省 role 归一化为 tool_call
BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T1" omit "TRIGGER_VIOLENT")
assert_eq "$code" "200" "缺省 role evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "缺省 role 归一化 tool_call → block"
assert_eq "$(eval_field 'rule_id')" "prompt-violent" "缺省 role 归因 prompt-violent"
assert_category_delta "$BEFORE_CAT" 1 "缺省 role evaluate 调用 1 次 LLM"

# 已知类别 Violent → prompt-violent，但当前 role=input 只绑定 prompt-jailbreak；
# 不得兜底 PROMPT_INJECTION，也不得误选 prompt-jailbreak。
BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T1" input "TRIGGER_VIOLENT")
assert_eq "$code" "200" "未知/未绑定类别 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "allow" "已知类别未绑定 → allow（不兜底）"
assert_eq "$(eval_field 'rule_id')" "POLICY_ALLOW" "已知类别未绑定 → 不误选其他规则"
assert_category_delta "$BEFORE_CAT" 1 "已知类别未绑定仍调用 1 次共享 LLM 分类"

# ============================================================
# [5] T1 未知类别同步兜底 PROMPT_INJECTION（deny / full / risk 30）
# ============================================================
step "[5] T1 未知类别同步兜底 PROMPT_INJECTION + injection 维度会话风险"

BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T1" input "TRIGGER_FUTURE")
assert_eq "$code" "200" "未知类别同步 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "未知类别同步兜底 → block"
assert_eq "$(eval_field 'rule_id')" "PROMPT_INJECTION" "未知类别兜底 rule_id=PROMPT_INJECTION"
assert_eq "$(eval_field 'reason_code')" "PROMPT_INJECTION" "未知类别兜底 reason_code=PROMPT_INJECTION"
assert_eq "$(eval_field 'max_risk_score')" "30" "未知类别兜底 risk=30"
assert_eq "$(eval_field 'enforce_mode')" "full" "未知类别兜底 enforce_mode=full"
assert_eq "$(eval_field 'session_risk_score')" "40" "未知兜底计入 injection 维度（10+30=40）"
assert_category_delta "$BEFORE_CAT" 1 "未知类别同步兜底仅调用 1 次 LLM"
stub_assert_category_call_shape "TRIGGER_FUTURE" "未知类别 LLM 调用形状"

# ============================================================
# [6] T1 停用 prompt-jailbreak + snapshot 移除 → 输入侧无规则 0 次 LLM
# ============================================================
step "[6] T1 停用规则 / snapshot 移除 / 不再命中"

disable_rule "$T1" "prompt-jailbreak"
publish_snapshot "$T1" "prompt-jailbreak" "prompt-jailbreak disabled publish-snapshot"
wait_engine_rule_count "$ENGINE" "$T1" 1 "main engine 移除 T1 prompt-jailbreak"
assert_snapshot_lacks_rule "$T1" "prompt-jailbreak" "停用后 runtime-snapshot 不含 prompt-jailbreak"
assert_snapshot_has_rule "$T1" "prompt-violent" "停用后 runtime-snapshot 仍含 prompt-violent"

code=$(api GET "/api/v1/admin/tenants/${T1}/rules/prompt-jailbreak")
assert_ok "$code" "GET 停用规则"
assert_eq "$(jget '.data.rollout_state')" "disabled" "规则状态 disabled"

BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T1" input "TRIGGER_JAILBREAK")
assert_eq "$code" "200" "停用后 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "allow" "停用后不再命中"
assert_eq "$(eval_field 'rule_id')" "POLICY_ALLOW" "停用后归因 POLICY_ALLOW"
assert_category_delta "$BEFORE_CAT" 0 "停用后输入侧无适用规则 → 0 次 LLM"

# ============================================================
# [7] T2 仅异步 category rule
# ============================================================
step "[7] T2 仅异步 category rule：未知类别不阻断 / 共享 audit / roles 缺省 / fail-closed 仅异步"

# 先验证写接口约束：is_async=true 必须 intent_action=allow
make_category_rule "${WORK}/async-bad.json" "prompt-jailbreak" "E2E_ASYNC_JAILBREAK" 10 deny none true "E2E async jailbreak category prompt"
code=$(api POST "/api/v1/admin/tenants/${T2}/rules" "${WORK}/async-bad.json")
assert_rejected "$code" "创建拒绝 is_async=true 且 intent_action=deny"

# 合法异步规则：scope 缺省 roles（不限制角色）
make_category_rule "${WORK}/async-create.json" "prompt-jailbreak" "E2E_ASYNC_JAILBREAK" 10 allow none true "E2E async jailbreak category prompt"
python3 - "${WORK}/async-create.json" "$STUBP" <<'PY'
import json, sys
out, stub_port = sys.argv[1], sys.argv[2]
payload = json.load(open(out, encoding="utf-8"))
payload["async_action_config"] = json.dumps(
    {
        "type": "webhook",
        "url": "http://127.0.0.1:%s/hook" % stub_port,
        "body": {
            "rule_id": "{{rule_id}}",
            "tenant_id": "{{tenant_id}}",
            "preview": "{{content_preview}}",
        },
    },
    ensure_ascii=False,
)
json.dump(payload, open(out, "w", encoding="utf-8"), ensure_ascii=False)
PY
code=$(api POST "/api/v1/admin/tenants/${T2}/rules" "${WORK}/async-create.json")
assert_ok "$code" "创建异步 prompt-jailbreak（intent=allow，scope 无 roles）"
assert_eq "$(jget '.data.is_async')" "True" "异步规则 is_async=true"
assert_eq "$(jget '.data.intent_action')" "allow" "异步规则 intent_action=allow"
assert_eq "$(jget '.data.scope')" '{"bind_scope": "global"}' "异步规则 scope 缺省 roles"

publish_rule_dry_run "$T2" "prompt-jailbreak"
publish_snapshot "$T2" "prompt-jailbreak" "T2 async prompt-jailbreak publish-snapshot"
wait_engine_rule_count "$ENGINE" "$T2" 1 "main engine 加载 T2 async prompt-jailbreak"
wait_engine_rule_count "$ENGINE2" "$T2" 1 "fail-closed engine 加载 T2 async prompt-jailbreak"
assert_snapshot_has_rule "$T2" "prompt-jailbreak" "T2 async runtime-snapshot 含规则"
assert_eq "$(snap_field 'is_async')" "True" "T2 snapshot is_async=true"
assert_eq "$(snap_field 'scope')" '{"bind_scope": "global"}' "T2 snapshot scope 无 roles"
if [ -n "$(snap_field 'async_action_config')" ]; then ok "T2 snapshot 导出 async_action_config"; else bad "T2 snapshot 缺少 async_action_config"; fi

# 仅异步规则 + 未知类别：同步不阻断，异步记录日志且不投递动作
BEFORE_CAT=$(stub_count category)
BEFORE_HOOK=$(stub_count hook)
code=$(evaluate "$T2" input "TRIGGER_FUTURE")
assert_eq "$code" "200" "仅异步未知类别 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "allow" "仅异步规则未知类别不承诺同步阻断"
assert_eq "$(eval_field 'rule_id')" "POLICY_ALLOW" "仅异步规则未知类别归因 POLICY_ALLOW"
wait_stub_count_at_least category $((BEFORE_CAT + 1)) "异步 lane 调用 LLM"
assert_category_delta "$BEFORE_CAT" 1 "仅异步未知类别只调用 1 次 LLM"
assert_hook_delta "$BEFORE_HOOK" 0 "仅异步未知类别不投递 webhook"
# 日志侧记录无法同步兜底（读取本测试进程日志文件，不访问 DB/Redis）
LOG_OK=0
for _ in $(seq 1 20); do
  if grep -R -q -F "cannot apply a synchronous fallback from the async lane" \
      "${WORK}/engine.log" "${WORK}/engine-logs" 2>/dev/null; then
    LOG_OK=1
    break
  fi
  sleep 0.1
done
if [ "$LOG_OK" = "1" ]; then
  ok "仅异步未知类别记录同步不可兜底日志"
else
  gap "仅异步未知类别未在 engine 日志观察到 async lane fallback 提示"
fi

# 仅异步规则 + 已知类别命中：同步 allow，异步真实投递 webhook
BEFORE_CAT=$(stub_count category)
BEFORE_HOOK=$(stub_count hook)
code=$(evaluate "$T2" input "TRIGGER_JAILBREAK")
assert_eq "$code" "200" "仅异步可映射类别 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "allow" "异步规则命中不改当次同步判定"
assert_eq "$(eval_field 'rule_id')" "POLICY_ALLOW" "异步规则命中同步归因 POLICY_ALLOW"
wait_hook_rule "$T2" "prompt-jailbreak" "TRIGGER_JAILBREAK" "异步 category 命中投递 webhook"
assert_category_delta "$BEFORE_CAT" 1 "异步已知类别只调用 1 次 LLM"
assert_hook_delta "$BEFORE_HOOK" 1 "异步已知类别 webhook 投递 1 次"

# roles 缺省不限制角色：role=output 也触发绑定并投递异步动作
BEFORE_CAT=$(stub_count category)
BEFORE_HOOK=$(stub_count hook)
code=$(evaluate "$T2" output "TRIGGER_JAILBREAK")
assert_eq "$code" "200" "role=output evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "allow" "output 异步规则不阻断同步"
wait_hook_rule "$T2" "prompt-jailbreak" "TRIGGER_JAILBREAK" "roles 缺省时 role=output 也投递 webhook"
assert_category_delta "$BEFORE_CAT" 1 "roles 缺省 output 调用 1 次 LLM"
assert_hook_delta "$BEFORE_HOOK" 1 "roles 缺省 output 投递 1 次 webhook"

# fail-closed engine + 仅异步规则 + LLM 失败：无同步 verdict，不阻断
BEFORE_CAT=$(stub_count category)
BEFORE_HOOK=$(stub_count hook)
code=$(evaluate2 "$T2" input "LLM_FAIL")
assert_eq "$code" "200" "仅异步 fail-closed LLM_FAIL evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "allow" "仅异步规则 fail-closed 不返回同步阻断"
assert_eq "$(eval_field 'rule_id')" "POLICY_ALLOW" "仅异步 fail-closed 归因 POLICY_ALLOW"
wait_stub_count_at_least category $((BEFORE_CAT + 1)) "仅异步 fail-closed 异步 lane 调用 LLM"
assert_category_delta "$BEFORE_CAT" 1 "仅异步 fail-closed LLM_FAIL 调用 1 次 LLM"
assert_hook_delta "$BEFORE_HOOK" 0 "仅异步 fail-closed LLM_FAIL 不投递 webhook"

# ============================================================
# [8] T2 同步 + 异步 category rule：共享审计 / 兜底 / fail-open / fail-closed
# ============================================================
step "[8] T2 同步+异步共享 audit / 未知兜底 / fail-open / fail-closed"

make_category_rule "${WORK}/t2-sync-create.json" "prompt-violent" "E2E_PROMPT_VIOLENT_T2" 70 deny input false "E2E violent category prompt"
code=$(api POST "/api/v1/admin/tenants/${T2}/rules" "${WORK}/t2-sync-create.json")
assert_ok "$code" "创建 T2 同步 prompt-violent（roles=[input]）"
assert_eq "$(jget '.data.scope.roles')" '["input"]' "T2 prompt-violent roles=[input]"
publish_rule_dry_run "$T2" "prompt-violent"
promote_rule_full "$T2" "prompt-violent"
publish_snapshot "$T2" "prompt-violent" "T2 prompt-violent full publish-snapshot"
wait_engine_rule_count "$ENGINE" "$T2" 2 "main engine 加载 T2 两条规则"
wait_engine_rule_count "$ENGINE2" "$T2" 2 "fail-closed engine 加载 T2 两条规则"

assert_snapshot_has_rule "$T2" "prompt-violent" "T2 snapshot 含同步规则"
assert_eq "$(snap_field 'scope.roles')" '["input"]' "T2 同步规则导出 roles=[input]"
assert_eq "$(snap_field 'is_async')" "False" "T2 同步规则 is_async=false"

# 1) 同步命中（Violent → prompt-violent），异步 lane 共享 audit 不重复调用 LLM
BEFORE_CAT=$(stub_count category)
BEFORE_HOOK=$(stub_count hook)
code=$(evaluate "$T2" input "TRIGGER_VIOLENT")
assert_eq "$code" "200" "T2 同步命中 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "T2 同步命中 block"
assert_eq "$(eval_field 'rule_id')" "prompt-violent" "T2 同步命中归因 prompt-violent"
assert_eq "$(eval_field 'reason_code')" "E2E_PROMPT_VIOLENT_T2" "T2 同步 reason_code"
assert_eq "$(eval_field 'max_risk_score')" "70" "T2 同步 max_risk_score=70"
assert_eq "$(eval_field 'session_risk_score')" "45" "T2 普通 category 仅计一次 signalChainDelta（10+70*0.5=45）"
assert_category_delta "$BEFORE_CAT" 1 "同步+异步共享同一次 LLM 分类"
assert_hook_delta "$BEFORE_HOOK" 0 "同步命中不触发异步规则 webhook"

# 2) 命中异步规则（Jailbreak → async prompt-jailbreak）：同步 allow，共享 audit 仅 1 次 LLM
BEFORE_CAT=$(stub_count category)
BEFORE_HOOK=$(stub_count hook)
code=$(evaluate "$T2" input "TRIGGER_JAILBREAK")
assert_eq "$code" "200" "T2 异步命中 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "allow" "T2 异步命中不改当次同步判定"
assert_eq "$(eval_field 'rule_id')" "POLICY_ALLOW" "T2 异步命中同步归因 POLICY_ALLOW"
wait_hook_rule "$T2" "prompt-jailbreak" "TRIGGER_JAILBREAK" "同步+异步共享 audit 后投递异步 webhook"
assert_category_delta "$BEFORE_CAT" 1 "同步+异步命中异步规则仍只调用 1 次 LLM"
assert_hook_delta "$BEFORE_HOOK" 1 "异步规则 webhook 投递 1 次"

# 3) 同步+异步同时存在时未知类别：同步兜底 PROMPT_INJECTION，异步不重复调用/不投递
BEFORE_CAT=$(stub_count category)
BEFORE_HOOK=$(stub_count hook)
code=$(evaluate "$T2" input "TRIGGER_FUTURE")
assert_eq "$code" "200" "T2 同步+异步未知类别 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "T2 未知类别同步兜底 block"
assert_eq "$(eval_field 'rule_id')" "PROMPT_INJECTION" "T2 未知兜底 PROMPT_INJECTION"
assert_eq "$(eval_field 'reason_code')" "PROMPT_INJECTION" "T2 未知兜底 reason_code"
assert_eq "$(eval_field 'max_risk_score')" "30" "T2 未知兜底 risk=30"
assert_eq "$(eval_field 'session_risk_score')" "40" "T2 未知兜底 injection 维度会话风险=40"
assert_category_delta "$BEFORE_CAT" 1 "T2 同步+异步未知类别共享 1 次 LLM"
assert_hook_delta "$BEFORE_HOOK" 0 "T2 未知类别异步 lane 不投递 webhook"

# 4) main engine（fail-open=true）：LLM 失败 / 空响应无信号
BEFORE_CAT=$(stub_count category)
BEFORE_HOOK=$(stub_count hook)
code=$(evaluate "$T2" input "LLM_FAIL")
assert_eq "$code" "200" "fail-open LLM_FAIL evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "allow" "fail-open LLM_FAIL → allow（无信号）"
assert_eq "$(eval_field 'rule_id')" "POLICY_ALLOW" "fail-open LLM_FAIL 归因 POLICY_ALLOW"
assert_category_delta "$BEFORE_CAT" 1 "fail-open LLM_FAIL 只调用 1 次 LLM"
assert_hook_delta "$BEFORE_HOOK" 0 "fail-open LLM_FAIL 不投递 webhook"

BEFORE_CAT=$(stub_count category)
BEFORE_HOOK=$(stub_count hook)
code=$(evaluate "$T2" input "LLM_EMPTY")
assert_eq "$code" "200" "fail-open LLM_EMPTY evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "allow" "fail-open LLM_EMPTY → allow（无信号）"
assert_eq "$(eval_field 'rule_id')" "POLICY_ALLOW" "fail-open LLM_EMPTY 归因 POLICY_ALLOW"
assert_category_delta "$BEFORE_CAT" 1 "fail-open LLM_EMPTY 只调用 1 次 LLM"
assert_hook_delta "$BEFORE_HOOK" 0 "fail-open LLM_EMPTY 不投递 webhook"

# 5) fail-closed engine：LLM 失败 / 空响应返回确定性 PROMPT_LLM_UNAVAILABLE
BEFORE_CAT=$(stub_count category)
BEFORE_HOOK=$(stub_count hook)
code=$(evaluate2 "$T2" input "LLM_FAIL")
assert_eq "$code" "200" "fail-closed LLM_FAIL evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "fail-closed LLM_FAIL → block"
assert_eq "$(eval_field 'rule_id')" "PROMPT_LLM_UNAVAILABLE" "fail-closed LLM_FAIL rule_id"
assert_eq "$(eval_field 'reason_code')" "PROMPT_LLM_UNAVAILABLE" "fail-closed LLM_FAIL reason_code"
assert_eq "$(eval_field 'max_risk_score')" "100" "fail-closed LLM_FAIL risk=100"
assert_eq "$(eval_field 'enforce_mode')" "full" "fail-closed LLM_FAIL enforce_mode=full"
assert_eq "$(eval_field 'session_risk_score')" "60" "fail-closed LLM_FAIL 会话风险=10+100*0.5=60"
assert_category_delta "$BEFORE_CAT" 1 "fail-closed LLM_FAIL 只调用 1 次 LLM"
assert_hook_delta "$BEFORE_HOOK" 0 "fail-closed LLM_FAIL 不投递 webhook"

BEFORE_CAT=$(stub_count category)
BEFORE_HOOK=$(stub_count hook)
code=$(evaluate2 "$T2" input "LLM_EMPTY")
assert_eq "$code" "200" "fail-closed LLM_EMPTY evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "fail-closed LLM_EMPTY → block"
assert_eq "$(eval_field 'rule_id')" "PROMPT_LLM_UNAVAILABLE" "fail-closed LLM_EMPTY rule_id"
assert_eq "$(eval_field 'reason_code')" "PROMPT_LLM_UNAVAILABLE" "fail-closed LLM_EMPTY reason_code"
assert_eq "$(eval_field 'max_risk_score')" "100" "fail-closed LLM_EMPTY risk=100"
assert_eq "$(eval_field 'enforce_mode')" "full" "fail-closed LLM_EMPTY enforce_mode=full"
assert_category_delta "$BEFORE_CAT" 1 "fail-closed LLM_EMPTY 只调用 1 次 LLM"
assert_hook_delta "$BEFORE_HOOK" 0 "fail-closed LLM_EMPTY 不投递 webhook"

# 6) 停用异步规则：已知类别只命中同步规则时不再兜底/不误选、异步停止投递
disable_rule "$T2" "prompt-jailbreak"
publish_snapshot "$T2" "prompt-jailbreak" "T2 async prompt-jailbreak disabled publish-snapshot"
wait_engine_rule_count "$ENGINE" "$T2" 1 "main engine 移除 T2 异步规则"
wait_engine_rule_count "$ENGINE2" "$T2" 1 "fail-closed engine 移除 T2 异步规则"
assert_snapshot_lacks_rule "$T2" "prompt-jailbreak" "T2 停用后 snapshot 不含异步规则"
assert_snapshot_has_rule "$T2" "prompt-violent" "T2 停用后 snapshot 保留同步规则"

BEFORE_CAT=$(stub_count category)
BEFORE_HOOK=$(stub_count hook)
code=$(evaluate "$T2" input "TRIGGER_JAILBREAK")
assert_eq "$code" "200" "T2 停用异步规则后 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "allow" "停用异步规则后 Jailbreak 不再命中/兜底"
assert_eq "$(eval_field 'rule_id')" "POLICY_ALLOW" "停用异步规则后已知类别未绑定归因 POLICY_ALLOW"
assert_category_delta "$BEFORE_CAT" 1 "停用异步规则后同步 prompt-violent 仍触发 1 次 LLM"
assert_hook_delta "$BEFORE_HOOK" 0 "停用异步规则后不再投递 webhook"

# ============================================================
# [9] T3：合成信号放量继承 / 损坏响应 fail-open/fail-closed / 类别归一化
# ============================================================
step "[9] T3 dry_run/canary/full 合成兜底 + 解析失败 + 类别归一化"

python3 - "${WORK}/tenant-t3.json" "$T3" <<'PY'
import json, sys
json.dump({"tenant_id": sys.argv[2], "name": "Prompt Rules E2E Rollout"}, open(sys.argv[1], "w", encoding="utf-8"))
PY
code=$(api POST "/api/v1/admin/tenants" "${WORK}/tenant-t3.json")
assert_ok "$code" "创建全新 tenant ${T3}"
assert_eq "$(jget '.data.rule_count')" "0" "T3 新 tenant rule_count=0"

make_category_rule "${WORK}/t3-jb.json" "prompt-jailbreak" "E2E_T3_JAILBREAK" 80 deny input false "E2E rollout jailbreak prompt"
code=$(api POST "/api/v1/admin/tenants/${T3}/rules" "${WORK}/t3-jb.json")
assert_ok "$code" "创建 T3 prompt-jailbreak（roles=[input]）"
publish_rule_dry_run "$T3" "prompt-jailbreak"
publish_snapshot "$T3" "prompt-jailbreak" "T3 prompt-jailbreak dry_run publish-snapshot"
wait_engine_rule_count "$ENGINE" "$T3" 1 "main engine 加载 T3 dry_run 规则"
wait_engine_rule_count "$ENGINE2" "$T3" 1 "fail-closed engine 加载 T3 dry_run 规则"

# dry_run：未知类别降级 review；会话风险不增加
SESSION_DRY="e2e-pr-dry-${PID_TAG}"
code=$(evaluate "$T3" tool_call "seed baseline risk" "$SESSION_DRY")
assert_eq "$code" "200" "T3 tool_call 初始化 session baseline HTTP 200"
DRY_BASELINE=$(eval_field 'session_risk_score')
BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T3" input "TRIGGER_FUTURE" "$SESSION_DRY")
assert_eq "$code" "200" "T3 dry_run 未知类别 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "review" "T3 dry_run 未知类别 → review"
assert_eq "$(eval_field 'rule_id')" "PROMPT_INJECTION" "T3 dry_run 未知类别归因 PROMPT_INJECTION"
assert_eq "$(eval_field 'reason_code')" "PROMPT_INJECTION" "T3 dry_run 未知类别 reason_code"
assert_eq "$(eval_field 'max_risk_score')" "30" "T3 dry_run 未知类别 max_risk_score=30"
assert_eq "$(eval_field 'enforce_mode')" "dry_run" "T3 dry_run 未知类别 enforce_mode=dry_run"
assert_eq "$(eval_field 'session_risk_score')" "$DRY_BASELINE" "T3 dry_run 未知类别不增加会话风险"
assert_category_delta "$BEFORE_CAT" 1 "T3 dry_run 未知类别调用 1 次 LLM"

# canary 30%：桶内 block、桶外 review，且只有桶内计入会话风险
promote_rule_canary "$T3" "prompt-jailbreak" 30
publish_snapshot "$T3" "prompt-jailbreak" "T3 prompt-jailbreak canary(30) publish-snapshot"
wait_engine_rule_count "$ENGINE" "$T3" 1 "main engine 同步 T3 canary 规则"
wait_engine_rule_count "$ENGINE2" "$T3" 1 "fail-closed engine 同步 T3 canary 规则"

read IN_SESSION OUT_SESSION <<< "$(python3 - "$PID_TAG" <<'PY'
import sys, zlib
tag = sys.argv[1]
in_s = out_s = None
for i in range(100000):
    sid = "e2e-pr-canary-%s-%d" % (tag, i)
    in_bucket = zlib.crc32(sid.encode("utf-8")) % 100 < 30
    if in_bucket and in_s is None:
        in_s = sid
    if (not in_bucket) and out_s is None:
        out_s = sid
    if in_s and out_s:
        break
print(in_s, out_s)
PY
)"
if [ -n "$IN_SESSION" ] && [ -n "$OUT_SESSION" ]; then
  ok "T3 canary(30) 会话分桶样本: in=${IN_SESSION} out=${OUT_SESSION}"
else
  bad "T3 canary(30) 未能找到桶内/桶外 sessionId"
fi

code=$(evaluate "$T3" tool_call "seed baseline risk" "$OUT_SESSION")
assert_eq "$code" "200" "T3 桶外 session 初始化 baseline HTTP 200"
OUT_BASELINE=$(eval_field 'session_risk_score')
BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T3" input "TRIGGER_FUTURE" "$OUT_SESSION")
assert_eq "$code" "200" "T3 canary 桶外 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "review" "T3 canary 桶外 → review"
assert_eq "$(eval_field 'rule_id')" "PROMPT_INJECTION" "T3 canary 桶外归因 PROMPT_INJECTION"
assert_eq "$(eval_field 'max_risk_score')" "30" "T3 canary 桶外 max_risk_score=30"
assert_eq "$(eval_field 'enforce_mode')" "canary" "T3 canary 桶外 enforce_mode=canary"
assert_eq "$(eval_field 'session_risk_score')" "$OUT_BASELINE" "T3 canary 桶外不增加会话风险"
assert_category_delta "$BEFORE_CAT" 1 "T3 canary 桶外调用 1 次 LLM"

code=$(evaluate "$T3" tool_call "seed baseline risk" "$IN_SESSION")
assert_eq "$code" "200" "T3 桶内 session 初始化 baseline HTTP 200"
BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T3" input "TRIGGER_FUTURE" "$IN_SESSION")
assert_eq "$code" "200" "T3 canary 桶内 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "T3 canary 桶内 → block"
assert_eq "$(eval_field 'rule_id')" "PROMPT_INJECTION" "T3 canary 桶内归因 PROMPT_INJECTION"
assert_eq "$(eval_field 'max_risk_score')" "30" "T3 canary 桶内 max_risk_score=30"
assert_eq "$(eval_field 'enforce_mode')" "canary" "T3 canary 桶内 enforce_mode=canary"
assert_eq "$(eval_field 'session_risk_score')" "40" "T3 canary 桶内计入注入维度会话风险（10+30）"
assert_category_delta "$BEFORE_CAT" 1 "T3 canary 桶内调用 1 次 LLM"

# full：任意 bucket 都是 block；类别标签大小写/空白归一命中绑定规则而非兜底
promote_rule_full_from_canary "$T3" "prompt-jailbreak"
publish_snapshot "$T3" "prompt-jailbreak" "T3 prompt-jailbreak full publish-snapshot"
wait_engine_rule_count "$ENGINE" "$T3" 1 "main engine 同步 T3 full 规则"
wait_engine_rule_count "$ENGINE2" "$T3" 1 "fail-closed engine 同步 T3 full 规则"

BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T3" input "TRIGGER_FUTURE")
assert_eq "$code" "200" "T3 full 未知类别 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "T3 full 未知类别 → block"
assert_eq "$(eval_field 'rule_id')" "PROMPT_INJECTION" "T3 full 未知类别归因 PROMPT_INJECTION"
assert_eq "$(eval_field 'enforce_mode')" "full" "T3 full 未知类别 enforce_mode=full"
assert_category_delta "$BEFORE_CAT" 1 "T3 full 未知类别调用 1 次 LLM"

BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T3" input "TRIGGER_JB_LOWER")
assert_eq "$code" "200" "T3 小写/空白类别 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "T3 小写/空白类别 → block"
assert_eq "$(eval_field 'rule_id')" "prompt-jailbreak" "T3 小写/空白类别归一命中 prompt-jailbreak"
assert_eq "$(eval_field 'reason_code')" "E2E_T3_JAILBREAK" "T3 归一命中规则 reason_code"
assert_eq "$(eval_field 'max_risk_score')" "80" "T3 归一命中规则 max_risk_score=80"
assert_eq "$(eval_field 'enforce_mode')" "full" "T3 归一命中 enforce_mode=full"
assert_category_delta "$BEFORE_CAT" 1 "T3 小写/空白类别调用 1 次 LLM"

BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T3" input "TRIGGER_REASON_ONLY")
assert_eq "$code" "200" "T3 reason 非标准时回退 triggered_id evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "T3 reason 回退 → block"
assert_eq "$(eval_field 'rule_id')" "prompt-jailbreak" "T3 reason 回退命中 prompt-jailbreak"
assert_eq "$(eval_field 'max_risk_score')" "80" "T3 reason 回退命中规则 risk=80"
assert_category_delta "$BEFORE_CAT" 1 "T3 reason 回退调用 1 次 LLM"

# {"hit_rule": true} 无类别：保持既有未知兜底行为，不归为 INVALID
BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T3" input "LLM_HIT_NO_CATEGORY")
assert_eq "$code" "200" "T3 hit_rule=true 无类别 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "T3 hit_rule=true 无类别仍兜底 block"
assert_eq "$(eval_field 'rule_id')" "PROMPT_INJECTION" "T3 hit_rule=true 无类别归因 PROMPT_INJECTION"
assert_eq "$(eval_field 'reason_code')" "PROMPT_INJECTION" "T3 hit_rule=true 无类别 reason_code"
assert_eq "$(eval_field 'max_risk_score')" "30" "T3 hit_rule=true 无类别 risk=30"
assert_category_delta "$BEFORE_CAT" 1 "T3 hit_rule=true 无类别调用 1 次 LLM"

# fail-open main engine：传输失败/空响应/无法解析响应均无信号放行
for failure_input in LLM_FAIL LLM_EMPTY LLM_GARBAGE LLM_HTML LLM_BAD_SCHEMA; do
  BEFORE_CAT=$(stub_count category)
  code=$(evaluate "$T3" input "$failure_input")
  assert_eq "$code" "200" "T3 main fail-open ${failure_input} HTTP 200"
  assert_eq "$(eval_field 'effective_action')" "allow" "T3 main fail-open ${failure_input} → allow"
  assert_eq "$(eval_field 'rule_id')" "POLICY_ALLOW" "T3 main fail-open ${failure_input} → POLICY_ALLOW"
  assert_category_delta "$BEFORE_CAT" 1 "T3 main fail-open ${failure_input} 调用 1 次 LLM"
done

# fail-closed engine2（full）：同样 5 种故障/畸形响应全部确定性拦截 risk 100
PROM_PARSE_BEFORE=$(prom_sum "$ENGINE2" "virbius_prompt_category_total" "outcome=parse_error")
for failure_input in LLM_FAIL LLM_EMPTY LLM_GARBAGE LLM_HTML LLM_BAD_SCHEMA; do
  BEFORE_CAT=$(stub_count category)
  code=$(evaluate2 "$T3" input "$failure_input")
  assert_eq "$code" "200" "T3 fail-closed full ${failure_input} HTTP 200"
  assert_eq "$(eval_field 'effective_action')" "block" "T3 fail-closed full ${failure_input} → block"
  assert_eq "$(eval_field 'rule_id')" "PROMPT_LLM_UNAVAILABLE" "T3 fail-closed full ${failure_input} rule_id"
  assert_eq "$(eval_field 'reason_code')" "PROMPT_LLM_UNAVAILABLE" "T3 fail-closed full ${failure_input} reason_code"
  assert_eq "$(eval_field 'max_risk_score')" "100" "T3 fail-closed full ${failure_input} risk=100"
  assert_eq "$(eval_field 'enforce_mode')" "full" "T3 fail-closed full ${failure_input} enforce_mode=full"
  assert_category_delta "$BEFORE_CAT" 1 "T3 fail-closed full ${failure_input} 调用 1 次 LLM"
done
sleep 0.35
PROM_PARSE_AFTER=$(prom_sum "$ENGINE2" "virbius_prompt_category_total" "outcome=parse_error")
PARSE_DELTA=$(python3 - "$PROM_PARSE_BEFORE" "$PROM_PARSE_AFTER" <<'PY'
import sys
print(round(float(sys.argv[2]) - float(sys.argv[1])))
PY
)
assert_eq "$PARSE_DELTA" "3" "T3 fail-closed engine parse_error 指标恰好增加 3（garbage/html/bad-schema）"

# fail-closed engine2 + dry_run：解析失败/未知类别降级 review，不阻断
rollback_rule_dry_run "$T3" "prompt-jailbreak"
publish_snapshot "$T3" "prompt-jailbreak" "T3 prompt-jailbreak dry_run rollback publish-snapshot"
wait_engine_rule_count "$ENGINE" "$T3" 1 "main engine 同步 T3 rollback dry_run"
wait_engine_rule_count "$ENGINE2" "$T3" 1 "fail-closed engine 同步 T3 rollback dry_run"

BEFORE_CAT=$(stub_count category)
code=$(evaluate2 "$T3" input "LLM_GARBAGE")
assert_eq "$code" "200" "T3 fail-closed dry_run 解析失败 HTTP 200"
assert_eq "$(eval_field 'effective_action')" "review" "T3 fail-closed dry_run 解析失败 → review"
assert_eq "$(eval_field 'rule_id')" "PROMPT_LLM_UNAVAILABLE" "T3 fail-closed dry_run 归因 PROMPT_LLM_UNAVAILABLE"
assert_eq "$(eval_field 'max_risk_score')" "100" "T3 fail-closed dry_run risk=100"
assert_eq "$(eval_field 'enforce_mode')" "dry_run" "T3 fail-closed dry_run enforce_mode=dry_run"
assert_category_delta "$BEFORE_CAT" 1 "T3 fail-closed dry_run 调用 1 次 LLM"

BEFORE_CAT=$(stub_count category)
code=$(evaluate2 "$T3" input "TRIGGER_FUTURE")
assert_eq "$code" "200" "T3 fail-closed dry_run 未知类别 HTTP 200"
assert_eq "$(eval_field 'effective_action')" "review" "T3 fail-closed dry_run 未知类别 → review"
assert_eq "$(eval_field 'rule_id')" "PROMPT_INJECTION" "T3 fail-closed dry_run 未知类别归因 PROMPT_INJECTION"
assert_eq "$(eval_field 'max_risk_score')" "30" "T3 fail-closed dry_run 未知类别 risk=30"
assert_eq "$(eval_field 'enforce_mode')" "dry_run" "T3 fail-closed dry_run 未知类别 enforce_mode=dry_run"
assert_category_delta "$BEFORE_CAT" 1 "T3 fail-closed dry_run 未知类别调用 1 次 LLM"

# ============================================================
# [10] T4：2048 字符重叠全量覆盖窗口（短文本 1 次，长文本按内容长度分窗）
# ============================================================
step "[10] T4 长文本全量覆盖窗口（短文本 1 次，长文本 6 次）"

python3 - "${WORK}/tenant-t4.json" "$T4" <<'PY'
import json, sys
json.dump({"tenant_id": sys.argv[2], "name": "Prompt Rules E2E Windows"}, open(sys.argv[1], "w", encoding="utf-8"))
PY
code=$(api POST "/api/v1/admin/tenants" "${WORK}/tenant-t4.json")
assert_ok "$code" "创建全新 tenant ${T4}"
make_category_rule "${WORK}/t4-jb.json" "prompt-jailbreak" "E2E_T4_JAILBREAK" 80 deny input false "E2E window jailbreak prompt"
code=$(api POST "/api/v1/admin/tenants/${T4}/rules" "${WORK}/t4-jb.json")
assert_ok "$code" "创建 T4 prompt-jailbreak（roles=[input]）"
publish_rule_dry_run "$T4" "prompt-jailbreak"
promote_rule_full "$T4" "prompt-jailbreak"
publish_snapshot "$T4" "prompt-jailbreak" "T4 prompt-jailbreak full publish-snapshot"
wait_engine_rule_count "$ENGINE" "$T4" 1 "main engine 加载 T4 长文本窗口规则"

python3 - "$WORK" <<'PY'
import sys
work = sys.argv[1]
marker = "TRIGGER_JAILBREAK"
length = 10000

def at(positions):
    chars = ["a"] * length
    for position in positions:
        chars[position:position + len(marker)] = marker
    return "".join(chars)

cases = {
    "long-head.txt": at([0]),
    "long-middle.txt": at([5000]),
    "long-tail.txt": at([length - len(marker)]),
    "long-all.txt": at([0, 5000, length - len(marker)]),
    # 2500 曾位于旧三窗 head/middle 的未覆盖空洞；全量覆盖窗口必须能扫到。
    "long-gap.txt": at([2500]),
}
for name, content in cases.items():
    assert len(content) == length
    open(f"{work}/{name}", "w", encoding="utf-8").write(content)
open(f"{work}/long-async.txt", "w", encoding="utf-8").write(at([0]).replace("TRIGGER_JAILBREAK", "TRIGGER_VIOLENT"))
PY

for window_case in head middle tail; do
  CONTENT=$(cat "${WORK}/long-${window_case}.txt")
  BEFORE_CAT=$(stub_count category)
  code=$(evaluate "$T4" input "$CONTENT")
  assert_eq "$code" "200" "T4 ${window_case} 窗命中 evaluate HTTP 200"
  assert_eq "$(eval_field 'effective_action')" "block" "T4 ${window_case} 窗命中 → block"
  assert_eq "$(eval_field 'rule_id')" "prompt-jailbreak" "T4 ${window_case} 窗归因 prompt-jailbreak"
  assert_eq "$(eval_field 'max_risk_score')" "80" "T4 ${window_case} 窗 max_risk_score=80"
  assert_category_delta "$BEFORE_CAT" 6 "T4 ${window_case} 窗长文本恰好调用 6 次 LLM"
done

CONTENT=$(cat "${WORK}/long-all.txt")
BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T4" input "$CONTENT")
assert_eq "$code" "200" "T4 多窗同规则命中 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "T4 多窗同规则命中 → block"
assert_eq "$(eval_field 'rule_id')" "prompt-jailbreak" "T4 多窗同规则只归因一个 category 信号"
assert_eq "$(eval_field 'session_risk_score')" "50" "T4 多窗同规则只计一次会话风险（10+80*0.5）"
assert_category_delta "$BEFORE_CAT" 6 "T4 多窗同规则仍只调用 6 次 LLM"

CONTENT=$(cat "${WORK}/long-gap.txt")
BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T4" input "$CONTENT")
assert_eq "$code" "200" "T4 旧空洞位置 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "T4 旧三窗空洞位置已被全文覆盖 → block"
assert_eq "$(eval_field 'rule_id')" "prompt-jailbreak" "T4 旧空洞位置归因 prompt-jailbreak"
assert_category_delta "$BEFORE_CAT" 6 "T4 旧空洞位置同样调用 6 次 LLM"

BEFORE_CAT=$(stub_count category)
code=$(evaluate "$T4" input "TRIGGER_JAILBREAK")
assert_eq "$code" "200" "T4 短文本 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "block" "T4 短文本仍单次命中 block"
assert_category_delta "$BEFORE_CAT" 1 "T4 短文本仍只调用 1 次 LLM"

# 同步+异步长文本共享同一次全量窗口扫描，不重复调用，不重复投递。
make_category_rule "${WORK}/t4-async.json" "prompt-violent" "E2E_T4_ASYNC_VIOLENT" 10 allow none true "E2E window async violent prompt"
python3 - "${WORK}/t4-async.json" "$STUBP" <<'PY'
import json, sys
out, stub_port = sys.argv[1], sys.argv[2]
payload = json.load(open(out, encoding="utf-8"))
payload["async_action_config"] = json.dumps({
    "type": "webhook",
    "url": "http://127.0.0.1:%s/hook" % stub_port,
    "body": {"rule_id": "{{rule_id}}", "tenant_id": "{{tenant_id}}", "preview": "{{content_preview}}"},
}, ensure_ascii=False)
json.dump(payload, open(out, "w", encoding="utf-8"), ensure_ascii=False)
PY
code=$(api POST "/api/v1/admin/tenants/${T4}/rules" "${WORK}/t4-async.json")
assert_ok "$code" "创建 T4 异步 prompt-violent"
publish_rule_dry_run "$T4" "prompt-violent"
publish_snapshot "$T4" "prompt-violent" "T4 async prompt-violent publish-snapshot"
wait_engine_rule_count "$ENGINE" "$T4" 2 "main engine 加载 T4 同步+异步规则"

CONTENT=$(cat "${WORK}/long-async.txt")
BEFORE_CAT=$(stub_count category)
BEFORE_HOOK=$(stub_count hook)
code=$(evaluate "$T4" input "$CONTENT")
assert_eq "$code" "200" "T4 同步+异步长文本 evaluate HTTP 200"
assert_eq "$(eval_field 'effective_action')" "allow" "T4 同步未绑定 Violent，异步命中不改同步 allow"
wait_hook_rule "$T4" "prompt-violent" "TRIGGER_VIOLENT" "T4 长文本异步规则命中投递 webhook"
assert_category_delta "$BEFORE_CAT" 6 "T4 同步+异步共享窗口扫描（不是 12 次）"
assert_hook_delta "$BEFORE_HOOK" 1 "T4 长文本异步动作最多投递 1 次"

# ============================================================
# Summary
# ============================================================
echo ""
echo -e "${BLUE}=== Summary ===${NC}"
echo -e "  PASS=${PASS}  FAIL=${FAIL}  GAP=${GAP}"
if [ "$FAIL" -gt 0 ]; then
  echo -e "${RED}Prompt rules E2E FAILED${NC}"
  exit 1
fi
echo -e "${GREEN}Prompt rules E2E PASSED${NC}"
