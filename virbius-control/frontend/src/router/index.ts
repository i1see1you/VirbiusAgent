import { createRouter, createWebHashHistory } from 'vue-router';

const routes = [
  { path: '/', redirect: '/lists' },
  { path: '/tenants', name: 'tenants', component: () => import('@/views/TenantsView.vue') },
  { path: '/lists', name: 'lists', component: () => import('@/views/ListsView.vue') },
  { path: '/image-lists', redirect: '/lists' },
  { path: '/cumulatives', name: 'cumulatives', component: () => import('@/views/CumulativesView.vue') },
  { path: '/tools', name: 'tools', component: () => import('@/views/ToolsView.vue') },
  { path: '/proxy', name: 'proxy', component: () => import('@/views/ProxyPolicyView.vue') },
  { path: '/delegated-credentials', name: 'delegated', component: () => import('@/views/DelegatedCredentialsView.vue') },
  { path: '/license', name: 'license', component: () => import('@/views/LicenseView.vue') },
  { path: '/kill-switch', name: 'kill-switch', component: () => import('@/views/KillSwitchView.vue') },
  { path: '/rules', name: 'rules', component: () => import('@/views/RulesView.vue') },
  { path: '/rollout', name: 'rollout', component: () => import('@/views/RolloutView.vue') },
  { path: '/audit-center', name: 'audit-center', component: () => import('@/views/AuditCenterView.vue') },
  { path: '/audit-integrity', name: 'audit-integrity', component: () => import('@/views/AuditIntegrityView.vue') },
  { path: '/alerts', name: 'alerts', component: () => import('@/views/AlertsView.vue') },
  { path: '/integrate', name: 'integrate', component: () => import('@/views/IntegrateView.vue') },
  { path: '/evaluation', name: 'evaluation', component: () => import('@/views/EvaluationView.vue') },
  { path: '/monitor', name: 'monitor', component: () => import('@/views/MonitorView.vue') },
  { path: '/challenge', name: 'challenge', component: () => import('@/views/ChallengeView.vue') },
  { path: '/trace', name: 'trace', component: () => import('@/views/TraceView.vue') }
];

const router = createRouter({
  history: createWebHashHistory(),
  routes
});

export default router;
