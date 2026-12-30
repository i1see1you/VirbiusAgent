<template>
  <el-config-provider :locale="epLocale">
    <div class="v-layout">
      <aside class="v-sidebar" :class="{ collapsed: session.sidebarCollapsed }">
        <div class="v-sidebar-head">
          <span class="v-sidebar-title">{{ t('nav.title') }}</span>
          <button class="v-sidebar-toggle" @click="session.toggleSidebar"
            :title="session.sidebarCollapsed ? t('nav.expand') : t('nav.collapse')">
            {{ session.sidebarCollapsed ? '▶' : '◀' }}
          </button>
        </div>
        <nav class="v-sidebar-nav">
          <div class="v-nav-section">
            <div class="v-nav-section-label">{{ t('nav.group-ops') }}</div>
            <button v-for="n in visibleOpsItems" :key="n.to" class="v-nav-item"
              :class="{ active: isActive(n.to) }" :title="t(n.label)" @click="go(n.to)">
              <span class="v-nav-icon" v-html="icons[n.name]"></span>
              <span class="v-nav-label">{{ t(n.label) }}</span>
              <span v-if="n.badge" class="v-nav-badge">{{ t(n.badge) }}</span>
            </button>
          </div>

          <div class="v-nav-section">
            <div class="v-nav-section-label">{{ t('nav.group-policy') }}</div>
            <div class="v-nav-group" :class="{ expanded: rulesExpanded }">
              <button class="v-nav-item v-nav-group-head"
                :class="{
                  active: rulesOnPage && !rulesChildrenVisible,
                  'in-section': rulesOnPage && rulesChildrenVisible
                }"
                :title="t('nav.rules')" @click="onRulesHead">
                <span class="v-nav-icon" v-html="icons.rules"></span>
                <span class="v-nav-label">{{ t('nav.rules') }}</span>
                <span class="v-nav-chevron">▼</span>
              </button>
              <div class="v-nav-sublist">
                <button v-for="l in layers" :key="l.key" class="v-nav-sub"
                  :class="{ active: isActive('/rules') && rules.currentLayer === l.key }"
                  :title="t(l.label)"
                  @click="selectLayer(l.key)">
                  <span class="v-nav-icon" v-html="icons[l.key]"></span>
                  <span class="v-nav-label">{{ t(l.label) }}</span>
                </button>
              </div>
            </div>
            <button v-for="n in policyItems" :key="n.to" class="v-nav-item"
              :class="{ active: isActive(n.to) }" :title="t(n.label)" @click="go(n.to)">
              <span class="v-nav-icon" v-html="icons[n.name]"></span>
              <span class="v-nav-label">{{ t(n.label) }}</span>
            </button>
          </div>

          <div class="v-nav-section">
            <div class="v-nav-section-label">{{ t('nav.group-assets') }}</div>
            <button v-for="n in assetItems" :key="n.to" class="v-nav-item"
              :class="{ active: isActive(n.to) }" :title="t(n.label)" @click="go(n.to)">
              <span class="v-nav-icon" v-html="icons[n.name]"></span>
              <span class="v-nav-label">{{ t(n.label) }}</span>
            </button>
          </div>

          <div class="v-nav-section">
            <div class="v-nav-section-label">{{ t('nav.group-platform') }}</div>
            <button v-for="n in platformItems" :key="n.to" class="v-nav-item"
              :class="{ active: isActive(n.to) }" :title="t(n.label)" @click="go(n.to)">
              <span class="v-nav-icon" v-html="icons[n.name]"></span>
              <span class="v-nav-label">{{ t(n.label) }}</span>
            </button>
          </div>
        </nav>
      </aside>

      <div class="v-main">
        <header class="v-topbar">
          <label class="topbar-field">
            <span>{{ t('topbar.tenant') }}</span>
            <el-select :model-value="tenantModel" filterable @change="onTenantChange">
              <el-option v-for="tn in tenants" :key="tn.id"
                :label="tn.id + ' · ' + (tn.name || '')" :value="tn.id" />
            </el-select>
          </label>
          <label class="topbar-field">
            <span>{{ t('topbar.operator') }}</span>
            <el-input :model-value="session.operatorName" style="width:150px"
              :placeholder="t('topbar.operator-placeholder')" clearable
              @change="onOperatorChange" @clear="onOperatorChange('')" />
          </label>
          <el-button size="small" @click="toggleLang">{{ locale === 'zh' ? t('topbar.lang-zh') : t('topbar.lang-en') }}</el-button>
          <el-button size="small" @click="logout">{{ t('topbar.logout') }}</el-button>
        </header>

        <div class="v-scroll">
          <router-view :key="routeKey" />
        </div>
      </div>
    </div>
  </el-config-provider>
</template>

<script setup lang="ts">
import { ref, computed, onMounted, watch } from 'vue';
import { useRouter, useRoute } from 'vue-router';
import { useI18n } from 'vue-i18n';
import { ElMessage, ElMessageBox } from 'element-plus';
import zhCn from 'element-plus/es/locale/lang/zh-cn';
import en from 'element-plus/es/locale/lang/en';
import { useSessionStore } from '@/stores/session';
import { useEvaluationStore } from '@/stores/evaluation';
import { useRulesStore, type LayerKey } from '@/stores/rules';
import { useFeedbackStore } from '@/stores/feedback';
import { adminRoot } from '@/api/client';
import { field } from '@/utils/format';

const { t, locale } = useI18n();
const router = useRouter();
const route = useRoute();
const session = useSessionStore();
const evaluationStore = useEvaluationStore();
const rules = useRulesStore();
const feedback = useFeedbackStore();

const epLocale = computed(() => (locale.value === 'zh' ? zhCn : en));

const icons: Record<string, string> = {
  tenants: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5"><circle cx="7" cy="7" r="2.5"/><path d="M2 17c0-3 2-5 5-5s5 2 5 5"/><circle cx="14" cy="7" r="2.5"/><path d="M11 17c0-3 2-5 4-5s4 2 4 5"/></svg>',
  lists: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M3.2 5.2 4.6 6.6 7 4"/><path d="M9 5.2h8"/><path d="M3.2 10.2 4.6 11.6 7 9"/><path d="M9 10.2h8"/><path d="M3.2 15.2 4.6 16.6 7 14"/><path d="M9 15.2h6"/></svg>',
  cumulatives: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M3.5 7.2h13"/><path d="M5.5 16.2V12M9 16.2V9.2M12.5 16.2V4.6M16 16.2V10.5"/></svg>',
  tools: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5"><circle cx="10" cy="10" r="3"/><path d="M10 7V3m0 14v-4m3-3h4M3 10h4"/></svg>',
  proxy: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M4 6h12M4 10h12M4 14h8"/><path d="M14.5 12.5 17 15l-2.5 2.5"/></svg>',
  delegated: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><circle cx="7" cy="8" r="3.2"/><path d="M9.6 10.4 16.5 17.3m-2.3-2.3 1.7-1.7m-3.7 0 1.7-1.7"/></svg>',
  license: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5"><path d="M5 18V3h10v15l-5-3-5 3z"/></svg>',
  kill: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5"><path d="M6.5 3h7L17 6.5v7L13.5 17h-7L3 13.5v-7L6.5 3z"/><path d="M7 7l6 6M13 7l-6 6"/></svg>',
  rules: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5"><path d="M4 3h12v14H4z"/><path d="M7 7h6M7 11h6"/></svg>',
  rollout: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5"><path d="M10 3v12M6 11l4 4 4-4"/><path d="M3 17h14"/></svg>',
  'audit-center': '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5"><circle cx="9" cy="9" r="5"/><path d="M13 13l4 4"/></svg>',
  alerts: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M10 3a5 5 0 0 0-5 5v3l-1.5 2.5h13L15 11V8a5 5 0 0 0-5-5z"/><path d="M8.2 16a1.8 1.8 0 0 0 3.6 0"/></svg>',
  integrity: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M10 2.8 16 5v5c0 3.6-2.6 6.3-6 7.2C6.6 16.3 4 13.6 4 10V5l6-2.2z"/><path d="M7.4 10.2 9.2 12l3.4-3.6"/></svg>',
  monitor: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5"><path d="M3 16l5-7 4 3 5-8"/></svg>',
  challenge: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5"><path d="M10 3l2.5 5 5.5.5-4 4 1 5.5L10 15l-5 3 1-5.5-4-4L7.5 8 10 3z"/></svg>',
  trace: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5"><circle cx="5" cy="5" r="1.5"/><circle cx="15" cy="10" r="1.5"/><circle cx="10" cy="16" r="1.5"/><path d="M6 6l8 3M16 11l-6 4"/></svg>',
  evaluation: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M4 3.2h9l3 3v10.6H4z"/><path d="M7 9h6M7 12h6M7 15h4"/><path d="M13 3.2v3h3"/></svg>',
  integrate: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M7 4h6a2 2 0 0 1 2 2v1"/><path d="M5 7h6a2 2 0 0 1 2 2v1"/><path d="M3 10h6a2 2 0 0 1 2 2v1"/><circle cx="15" cy="15" r="2.4"/></svg>',
  cloud: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M6.2 15.2h7.6a2.9 2.9 0 0 0 .3-5.78 4.1 4.1 0 0 0-7.9-1.15A3 3 0 0 0 6.2 15.2Z"/></svg>',
  gateway: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="M4 16.5V7.2a6 6 0 0 1 12 0v9.3"/><path d="M4 16.5h12"/><path d="M10 16.5V9"/></svg>',
  edge: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><rect x="6" y="2.8" width="8" height="14.4" rx="1.6"/><path d="M9 15.2h2"/></svg>',
  kernel: '<svg viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"><path d="m10 2.8 6.2 3.6v7.2L10 17.2 3.8 13.6V6.4Z"/><circle cx="10" cy="10" r="2.2"/></svg>'
};

// 「评估」入口默认隐藏：仅当集成已启用且已接入（configured=true，即安装并配置了 base-url）时显示。
// 未安装时导航干净；安装后状态刷新即自动出现（无需重启）。直接访问 /evaluation 仍可做初始配置。
const visibleOpsItems = computed(() =>
  opsItems.filter((n) => n.name !== 'evaluation'
    || (evaluationStore.status?.enabled !== false && evaluationStore.status?.configured === true)));
const opsItems = [
  { to: '/challenge', name: 'challenge', label: 'nav.challenge' },
  { to: '/monitor', name: 'monitor', label: 'nav.monitor' },
  { to: '/integrate', name: 'integrate', label: 'nav.integrate' },
  { to: '/evaluation', name: 'evaluation', label: 'nav.evaluation', badge: 'nav.commercial' },
  { to: '/trace', name: 'trace', label: 'nav.trace' },
  { to: '/audit-center', name: 'audit-center', label: 'nav.audit-center' },
  { to: '/audit-integrity', name: 'integrity', label: 'nav.audit-integrity' },
  { to: '/alerts', name: 'alerts', label: 'nav.alerts' }
];
const policyItems = [
  { to: '/rollout', name: 'rollout', label: 'nav.rollout' }
];
const assetItems = [
  { to: '/lists', name: 'lists', label: 'nav.lists' },
  { to: '/cumulatives', name: 'cumulatives', label: 'nav.cumulatives' },
  { to: '/tools', name: 'tools', label: 'nav.tools' },
  { to: '/proxy', name: 'proxy', label: 'nav.proxy' },
  { to: '/delegated-credentials', name: 'delegated', label: 'nav.delegated' },
  { to: '/license', name: 'license', label: 'nav.license' },
  { to: '/kill-switch', name: 'kill', label: 'nav.kill-switch' }
];
const platformItems = [
  { to: '/tenants', name: 'tenants', label: 'nav.tenants' }
];
const layers: { key: LayerKey; label: string }[] = [
  { key: 'cloud', label: 'nav.cloud' },
  { key: 'gateway', label: 'nav.gateway' },
  { key: 'edge', label: 'nav.edge' },
  { key: 'kernel', label: 'nav.kernel' }
];

const rulesExpanded = ref(true);
const tenants = ref<{ id: string; name: string }[]>([]);
const tenantModel = computed(() => session.tenant);
const rulesOnPage = computed(() => route.path === '/rules');
const rulesChildrenVisible = computed(() => rulesExpanded.value && !session.sidebarCollapsed);

const routeKey = computed(() => route.path + ':' + session.tenant + ':' + rules.currentLayer);

watch(() => feedback.logMsg, (msg) => {
  if (!msg) return;
  if (feedback.logLevel !== 'err') {
    const typeMap: Record<string, 'success' | 'warning' | 'info'> = {
      ok: 'success', warn: 'warning', info: 'info'
    };
    ElMessage({ message: msg, type: typeMap[feedback.logLevel] || 'info', duration: 3000, showClose: true, zIndex: 5200 });
  }
  feedback.clear();
});

function isActive(to: string) { return route.path === to; }

async function go(to: string) {
  if (to !== '/rules' && route.path === '/rules' && rules.ruleFormDirty) {
    try { await ElMessageBox.confirm(t('rules.confirm-unsaved'), { type: 'warning' }); }
    catch { return; }
    rules.resetDirty();
  }
  feedback.clear();
  router.push(to);
}

async function onRulesHead() {
  if (route.path !== '/rules') {
    feedback.clear();
    router.push('/rules');
  } else {
    rulesExpanded.value = !rulesExpanded.value;
  }
}

async function selectLayer(l: LayerKey) {
  if (rules.ruleFormDirty) {
    try { await ElMessageBox.confirm(t('rules.confirm-unsaved'), { type: 'warning' }); }
    catch { return; }
    rules.resetDirty();
  }
  rulesExpanded.value = true;
  rules.setLayer(l);
  feedback.clear();
  if (route.path !== '/rules') router.push('/rules');
}

async function loadTenants() {
  try {
    const data = await adminRoot<any[]>('/tenants');
    tenants.value = (data || []).map((x: any) => ({
      id: field(x, 'tenant_id', 'tenantId') || '',
      name: field(x, 'name') || ''
    }));
    if (tenants.value.length && !tenants.value.some(x => x.id === tenantModel.value)) {
      session.setTenant(tenants.value[0].id);
    }
  } catch (e: any) {
    feedback.log(e.message, 'err');
  }
}

function onTenantChange(v: string) {
  session.setTenant(v);
}
function onOperatorChange(v: string) {
  session.setOperatorName(v);
}
function toggleLang() {
  const next = locale.value === 'zh' ? 'en' : 'zh';
  locale.value = next;
  session.setLocale(next as any);
}

async function logout() {
  await fetch('/ui/logout', { method: 'POST', credentials: 'same-origin' });
  window.location.href = '/ui/login';
}

onMounted(() => {
  loadTenants();
  void evaluationStore.load();
});
</script>
