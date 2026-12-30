<template>
  <div class="v-card">
    <div class="ks-title-row">
      <h2 class="v-card-title">{{ t('ks.title') }}</h2>
    </div>
    <p class="v-empty-hint" style="margin:12px 0">{{ t('ks.desc') }}</p>
    <div class="v-row" style="margin-bottom:12px">
      <el-button @click="load">{{ t('common.refresh') }}</el-button>
      <span v-if="activeCount > 0" class="v-hint" style="margin:0;color:var(--el-color-danger)">
        {{ t('ks.active-count', [activeCount]) }}
      </span>
    </div>

    <h3 class="ks-section-title">{{ t('ks.section-current') }}</h3>
    <el-table v-loading="loading" :data="rows" size="small" border stripe :empty-text="t('ks.empty')">
      <el-table-column :label="t('ks.header-agent')" min-width="140">
        <template #default="{ row }">{{ row.agent_name || t('common.none') }}</template>
      </el-table-column>
      <el-table-column :label="t('ks.header-app')" min-width="140">
        <template #default="{ row }"><code>{{ row.app_id }}</code></template>
      </el-table-column>
      <el-table-column :label="t('ks.header-status')" width="110">
        <template #default="{ row }">
          <el-tag size="small" :type="statusTagType(row.kill_status)" effect="plain">
            {{ statusLabel(row.kill_status) }}
          </el-tag>
        </template>
      </el-table-column>
      <el-table-column :label="t('ks.header-reason')" min-width="180" show-overflow-tooltip>
        <template #default="{ row }">{{ row.kill_state?.reason || '' }}</template>
      </el-table-column>
      <el-table-column :label="t('ks.header-operator')" width="150" show-overflow-tooltip>
        <template #default="{ row }">{{ row.kill_state?.operator_id || '-' }}</template>
      </el-table-column>
      <el-table-column :label="t('ks.header-updated')" width="170">
        <template #default="{ row }">{{ row.kill_state?.updated_at || '' }}</template>
      </el-table-column>
      <el-table-column :label="t('ks.header-actions')" width="150">
        <template #default="{ row }">
          <el-button v-if="row.kill_status === 'active'" size="small" type="success" plain @click="release(row)">
            {{ t('ks.btn-release') }}
          </el-button>
          <el-button v-else size="small" type="danger" @click="kill(row)">
            {{ t('ks.btn-kill') }}
          </el-button>
        </template>
      </el-table-column>
    </el-table>

    <div class="ks-section-head">
      <h3 class="ks-section-title">{{ t('ks.section-history') }}</h3>
      <span class="v-hint" style="margin:0">{{ t('ks.history-note') }}</span>
    </div>
    <el-table v-loading="loading" :data="history" size="small" border stripe :empty-text="t('ks.history-empty')">
      <el-table-column :label="t('ks.header-time')" width="180">
        <template #default="{ row }">{{ fmtTime(row.intercepted_at) }}</template>
      </el-table-column>
      <el-table-column :label="t('ks.header-app')" min-width="150">
        <template #default="{ row }"><code>{{ row.app_id || '-' }}</code></template>
      </el-table-column>
      <el-table-column :label="t('ks.header-operation')" width="120">
        <template #default="{ row }">
          <el-tag size="small" :type="operationTagType(row)" effect="plain">
            {{ operationLabel(row) }}
          </el-tag>
        </template>
      </el-table-column>
      <el-table-column :label="t('ks.header-operator')" min-width="150" show-overflow-tooltip>
        <template #default="{ row }">{{ row.operator_id || '-' }}</template>
      </el-table-column>
      <el-table-column :label="t('ks.header-reason')" min-width="180" show-overflow-tooltip>
        <template #default="{ row }">{{ row.reason || '-' }}</template>
      </el-table-column>
      <el-table-column :label="t('ks.header-stop-id')" min-width="220" show-overflow-tooltip>
        <template #default="{ row }"><code>{{ row.stop_id || row.trace_id || '-' }}</code></template>
      </el-table-column>
    </el-table>
  </div>
</template>

<script setup lang="ts">
import { computed, onMounted, ref } from 'vue';
import { ElMessage, ElMessageBox } from 'element-plus';
import { useI18n } from 'vue-i18n';
import { admin } from '@/api/client';
import { fmtTime } from '@/utils/format';

const { t } = useI18n();
const licenses = ref<any[]>([]);
const states = ref<any[]>([]);
const history = ref<any[]>([]);
const loading = ref(false);

const rows = computed(() => {
  const appIds = new Set<string>();
  for (const lic of licenses.value) {
    if (lic?.app_id) appIds.add(lic.app_id);
  }
  for (const st of states.value) {
    if (st?.app_id) appIds.add(st.app_id);
  }
  const licenseByApp: Record<string, any> = {};
  for (const lic of licenses.value) licenseByApp[lic.app_id] = lic;
  const stateByApp: Record<string, any> = {};
  for (const st of states.value) stateByApp[st.app_id] = st;

  return Array.from(appIds).map((appId) => {
    const lic = licenseByApp[appId] || {};
    const st = stateByApp[appId];
    return {
      ...lic,
      app_id: appId,
      kill_state: st,
      kill_status: st?.status === 'active' ? 'active' : (st?.status === 'released' ? 'released' : 'normal')
    };
  }).sort((a, b) => statusRank(a.kill_status) - statusRank(b.kill_status));
});
const activeCount = computed(() => rows.value.filter(r => r.kill_status === 'active').length);

function statusRank(status: string): number {
  if (status === 'active') return 0;
  if (status === 'released') return 1;
  return 2;
}
function statusTagType(status: string): 'danger' | 'warning' | 'success' {
  if (status === 'active') return 'danger';
  if (status === 'released') return 'warning';
  return 'success';
}
function statusLabel(status: string): string {
  if (status === 'active') return t('ks.status-active');
  if (status === 'released') return t('ks.status-released');
  return t('ks.status-normal');
}
function operationLabel(row: any): string {
  if (row?.operation === 'kill' || row?.reason_code === 'AGENT_KILL_ACTIVATED') return t('ks.op-kill');
  if (row?.operation === 'release' || row?.reason_code === 'AGENT_KILL_RELEASED') return t('ks.op-release');
  return row?.reason_code || '-';
}
function operationTagType(row: any): 'danger' | 'success' | 'info' {
  if (row?.operation === 'kill' || row?.reason_code === 'AGENT_KILL_ACTIVATED') return 'danger';
  if (row?.operation === 'release' || row?.reason_code === 'AGENT_KILL_RELEASED') return 'success';
  return 'info';
}

async function load() {
  loading.value = true;
  try {
    const [lic, st, hist] = await Promise.all([
      admin<any[]>('/licenses/list'),
      admin<any[]>('/agent-kills'),
      admin<any[]>('/agent-kills/history?limit=200')
    ]);
    licenses.value = lic || [];
    states.value = st || [];
    history.value = hist || [];
  } catch (e: any) {
    ElMessage.error(e?.message || 'load failed');
  } finally {
    loading.value = false;
  }
}

async function askReason(title: string): Promise<string | null> {
  try {
    const { value } = await ElMessageBox.prompt(t('ks.reason-prompt'), title, {
      inputPattern: /\S.{3,}/,
      inputErrorMessage: t('ks.reason-required'),
      confirmButtonText: t('common.confirm'),
      cancelButtonText: t('common.cancel')
    });
    return value;
  } catch {
    return null;
  }
}

async function kill(row: any) {
  const reason = await askReason(`${t('ks.btn-kill')} · ${row.app_id}`);
  if (!reason) return;
  try {
    const res = await admin<any>(`/agents/${encodeURIComponent(row.app_id)}/kill`, {
      method: 'POST', body: JSON.stringify({ reason })
    });
    if (res?.published === false) ElMessage.warning(t('ks.published-false'));
    else ElMessage.success(t('ks.killed'));
    await load();
  } catch (e: any) {
    ElMessage.error(e?.message || 'kill failed');
  }
}

async function release(row: any) {
  const reason = await askReason(`${t('ks.btn-release')} · ${row.app_id}`);
  if (!reason) return;
  try {
    const res = await admin<any>(`/agents/${encodeURIComponent(row.app_id)}/release`, {
      method: 'POST', body: JSON.stringify({ reason })
    });
    if (res?.published === false) ElMessage.warning(t('ks.published-false'));
    else ElMessage.success(t('ks.released'));
    await load();
  } catch (e: any) {
    ElMessage.error(e?.message || 'release failed');
  }
}

onMounted(load);
</script>

<style scoped>
.ks-section-title {
  margin: 18px 0 8px;
  font-size: 14px;
  font-weight: 600;
}
.ks-section-head {
  display: flex;
  align-items: baseline;
  gap: 10px;
  margin-top: 20px;
}
.ks-section-head .ks-section-title {
  margin: 8px 0;
}
</style>
