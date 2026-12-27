<template>
  <div class="v-card">
    <h2 class="v-card-title">{{ t('proxy.title') }}</h2>
    <p class="v-empty-hint">{{ t('proxy.hint') }}</p>

    <div class="v-section">
      <h3>{{ t('proxy.upstreams') }}</h3>
      <el-table :data="form.upstreams" size="small" border>
        <el-table-column :label="t('proxy.col-name')" width="140">
          <template #default="{ row }"><el-input v-model="row.name" /></template>
        </el-table-column>
        <el-table-column :label="t('proxy.col-transport')" width="170">
          <template #default="{ row }">
            <el-select v-model="row.transport">
              <el-option value="auto" :label="t('proxy.transport-auto')" />
              <el-option value="sse" :label="t('proxy.transport-sse')" />
              <el-option value="streamable-http" :label="t('proxy.transport-http')" />
              <el-option value="stdio" :label="t('proxy.transport-stdio')" />
            </el-select>
          </template>
        </el-table-column>
        <el-table-column :label="t('proxy.col-url')" width="200">
          <template #default="{ row }">
            <el-input v-if="row.transport !== 'stdio'" v-model="row.url" />
          </template>
        </el-table-column>
        <el-table-column :label="t('proxy.col-http-path')" width="120">
          <template #default="{ row }">
            <el-input v-if="row.transport === 'streamable-http' || row.transport === 'auto'" v-model="row.http_path" />
          </template>
        </el-table-column>
        <el-table-column :label="t('proxy.col-sse')" width="120">
          <template #default="{ row }">
            <el-input v-if="row.transport === 'sse' || row.transport === 'auto'" v-model="row.sse_path" />
          </template>
        </el-table-column>
        <el-table-column :label="t('proxy.col-command')" width="150">
          <template #default="{ row }">
            <el-input v-if="row.transport === 'stdio'" v-model="row.command" />
          </template>
        </el-table-column>
        <el-table-column :label="t('proxy.col-args')" width="200">
          <template #default="{ row }">
            <el-input v-if="row.transport === 'stdio'" v-model="row.args_text" />
          </template>
        </el-table-column>
        <el-table-column :label="t('proxy.col-env')" width="200">
          <template #default="{ row }">
            <el-input v-if="row.transport === 'stdio'" v-model="row.env_text" />
          </template>
        </el-table-column>
        <el-table-column :label="t('proxy.col-cwd')" width="150">
          <template #default="{ row }">
            <el-input v-if="row.transport === 'stdio'" v-model="row.cwd" />
          </template>
        </el-table-column>
        <el-table-column :label="t('proxy.col-timeout')" width="130">
          <template #default="{ row }">
            <el-input-number v-model="row.timeout_ms" :min="1000" :max="300000" :step="1000" controls-position="right" />
          </template>
        </el-table-column>
        <el-table-column width="80">
          <template #default="{ $index }">
            <el-button type="danger" link @click="form.upstreams.splice($index, 1)">{{ t('common.delete') }}</el-button>
          </template>
        </el-table-column>
      </el-table>
      <el-button style="margin-top:8px" @click="addUpstream">{{ t('proxy.add-upstream') }}</el-button>
    </div>

    <div class="v-section">
      <h3>{{ t('proxy.ttl') }}</h3>
      <el-input-number v-model="form.session_ttl_secs" :min="30" :max="604800" />
    </div>

    <div class="v-section">
      <h3>{{ t('proxy.fallback') }}</h3>
      <el-select v-model="form.fallback_policy" style="width:240px">
        <el-option value="minimum_privilege" :label="t('proxy.fallback-min')" />
        <el-option value="default_deny" :label="t('proxy.fallback-deny')" />
        <el-option value="audit_only" :label="t('proxy.fallback-audit')" />
      </el-select>
    </div>

    <div class="v-section">
      <h3>{{ t('proxy.fast') }}</h3>
      <div class="v-row">
        <el-checkbox v-model="form.fast_path.enabled">{{ t('proxy.fast-on') }}</el-checkbox>
        <span>{{ t('proxy.warmup') }}</span>
        <el-input-number v-model="form.fast_path.warmup_calls" :min="0" :max="10000" />
        <span>{{ t('proxy.risk') }}</span>
        <el-input-number v-model="form.fast_path.risk_threshold" :min="0" :max="100" />
      </div>
    </div>

    <div class="v-section">
      <h3>{{ t('proxy.failover') }}</h3>
      <div class="v-row">
        <el-checkbox v-model="form.failover.high_risk_fail_closed">{{ t('proxy.fail-closed') }}</el-checkbox>
        <el-checkbox v-model="form.failover.low_risk_fail_open">{{ t('proxy.fail-open') }}</el-checkbox>
        <span>{{ t('proxy.timeout') }}</span>
        <el-input-number v-model="form.failover.engine_timeout_ms" :min="100" :max="60000" :step="100" />
      </div>
    </div>

    <div class="v-section">
      <h3>{{ t('proxy.review') }}</h3>
      <div class="v-row">
        <el-checkbox v-model="form.output_review.enabled">{{ t('proxy.review-on') }}</el-checkbox>
        <span>{{ t('proxy.min-len') }}</span>
        <el-input-number v-model="form.output_review.min_text_length" :min="0" :max="1000000" />
        <span>{{ t('proxy.min-risk') }}</span>
        <el-input-number v-model="form.output_review.min_risk_score" :min="0" :max="100" />
        <el-checkbox v-model="form.output_review.fail_open">{{ t('proxy.review-open') }}</el-checkbox>
      </div>
    </div>

    <div class="v-section">
      <h3>{{ t('proxy.sti') }}</h3>
      <div class="v-row">
        <el-checkbox v-model="form.sti.enabled">{{ t('proxy.review-on') }}</el-checkbox>
        <span>{{ t('proxy.min-len') }}</span>
        <el-input-number v-model="form.sti.min_text_length" :min="0" :max="1000000" />
        <span>{{ t('proxy.min-risk') }}</span>
        <el-input-number v-model="form.sti.min_risk_score" :min="0" :max="100" />
        <el-checkbox v-model="form.sti.fail_open">{{ t('proxy.review-open') }}</el-checkbox>
      </div>
      <div class="v-row">
        <el-checkbox v-model="form.sti.external_tools_exempt">{{ t('proxy.sti-exempt') }}</el-checkbox>
        <span>{{ t('proxy.sti-tools') }}</span>
        <el-input v-model="stiToolsText" :placeholder="t('proxy.sti-tools-ph')" style="width: 320px" />
      </div>
    </div>

    <div class="v-section">
      <h3>{{ t('proxy.memory') }}</h3>
      <div class="v-row">
        <el-checkbox v-model="form.memory.enabled">{{ t('proxy.memory-on') }}</el-checkbox>
        <span>{{ t('proxy.max-entry') }}</span>
        <el-input-number v-model="form.memory.max_entry_size" :min="1" :max="1000000" />
      </div>
      <el-input v-model="patternText" :placeholder="t('proxy.patterns')" style="margin-top:8px;max-width:480px" />
    </div>

    <el-button type="primary" :loading="saving" @click="save">{{ t('proxy.save') }}</el-button>
  </div>
</template>

<script setup lang="ts">
import { onMounted, reactive, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { admin, jsonBody } from '@/api/client';
import { useFeedbackStore } from '@/stores/feedback';
import { useSessionStore } from '@/stores/session';

const { t } = useI18n();
const feedback = useFeedbackStore();
const session = useSessionStore();
const saving = ref(false);
const patternText = ref('');

type UpstreamRow = {
  name: string;
  transport: string;
  url: string;
  sse_path: string;
  http_path: string;
  command: string;
  args_text: string;
  env_text: string;
  cwd: string;
  timeout_ms: number;
};

function emptyUpstream(): UpstreamRow {
  return {
    name: '',
    transport: 'auto',
    url: '',
    sse_path: '/sse',
    http_path: '/mcp',
    command: '',
    args_text: '',
    env_text: '',
    cwd: '',
    timeout_ms: 30000
  };
}

const form = reactive({
  upstreams: [] as UpstreamRow[],
  session_ttl_secs: 1800,
  fallback_policy: 'minimum_privilege',
  fast_path: { enabled: true, warmup_calls: 5, risk_threshold: 30 },
  failover: { high_risk_fail_closed: true, low_risk_fail_open: false, engine_timeout_ms: 10000 },
  output_review: { enabled: true, min_text_length: 128, min_risk_score: 50, fail_open: true },
  sti: {
    enabled: true,
    min_text_length: 128,
    min_risk_score: 50,
    external_tools_exempt: true,
    external_tools: [] as string[],
    fail_open: true
  },
  memory: { enabled: false, max_entry_size: 4096 }
});

const stiToolsText = ref('');

function addUpstream() {
  form.upstreams.push(emptyUpstream());
}

function rowToUpstream(u: UpstreamRow) {
  const base: Record<string, unknown> = {
    name: u.name.trim(),
    transport: u.transport,
    timeout_ms: u.timeout_ms
  };
  if (u.transport === 'stdio') {
    base.command = u.command.trim();
    const args = u.args_text.split(/\s+/).map(s => s.trim()).filter(Boolean);
    if (args.length) base.args = args;
    const env: Record<string, string> = {};
    u.env_text.split(',').map(s => s.trim()).filter(Boolean).forEach(pair => {
      const i = pair.indexOf('=');
      if (i > 0) env[pair.slice(0, i).trim()] = pair.slice(i + 1).trim();
    });
    if (Object.keys(env).length) base.env = env;
    if (u.cwd.trim()) base.cwd = u.cwd.trim();
  } else {
    base.url = u.url.trim();
    base.sse_path = u.sse_path.trim() || '/sse';
    base.http_path = u.http_path.trim() || '/mcp';
  }
  return base;
}

function apply(data: any) {
  form.upstreams = (data.upstreams || []).map((u: any) => ({
    name: u.name || '',
    transport: u.transport || 'auto',
    url: u.url || '',
    sse_path: u.sse_path || '/sse',
    http_path: u.http_path || '/mcp',
    command: u.command || '',
    args_text: (u.args || []).join(' '),
    env_text: Object.entries(u.env || {}).map(([k, v]) => `${k}=${v}`).join(','),
    cwd: u.cwd || '',
    timeout_ms: u.timeout_ms ?? 30000
  }));
  form.session_ttl_secs = data.session_ttl_secs ?? 1800;
  form.fallback_policy = data.fallback_policy || 'minimum_privilege';
  Object.assign(form.fast_path, data.fast_path || {});
  Object.assign(form.failover, data.failover || {});
  Object.assign(form.output_review, data.output_review || {});
  Object.assign(form.sti, data.sti || {});
  form.sti.external_tools = Array.isArray(form.sti.external_tools) ? form.sti.external_tools : [];
  stiToolsText.value = form.sti.external_tools.join(', ');
  Object.assign(form.memory, data.memory || {});
  patternText.value = (data.memory?.tool_patterns || []).join(', ');
}

async function load() {
  try {
    apply(await admin<any>('/proxy-policy'));
  } catch (e: any) {
    feedback.log(e.message, 'err');
  }
}

async function save() {
  const invalid = form.upstreams.some(u =>
    !u.name.trim() || (u.transport === 'stdio' ? !u.command.trim() : !u.url.trim())
  );
  if (invalid) {
    feedback.log(t('proxy.upstream-target-required'), 'warn');
    return;
  }
  saving.value = true;
  try {
    const body = {
      ...form,
      upstreams: form.upstreams.map(rowToUpstream),
      sti: {
        ...form.sti,
        external_tools: stiToolsText.value.split(',').map(s => s.trim()).filter(Boolean)
      },
      memory: {
        ...form.memory,
        tool_patterns: patternText.value.split(',').map(s => s.trim()).filter(Boolean)
      }
    };
    apply(await admin<any>('/proxy-policy', { method: 'PUT', body: jsonBody(body) }));
    feedback.log(t('proxy.saved'), 'ok');
  } catch (e: any) {
    feedback.log(e.message, 'err');
  } finally {
    saving.value = false;
  }
}

onMounted(load);
watch(() => session.tenant, load);
</script>
