<template>
  <div class="v-card">
    <div class="rules-title-row">
      <h2 class="v-card-title">{{ t('rules.title') }}</h2>
      <el-tooltip placement="top" :show-after="200" :z-index="4200" popper-class="rules-help-popper">
        <template #content>
          <p>{{ t('rules.desc-short') }}</p>
          <p v-html="t('hint.rules')"></p>
        </template>
        <button type="button" class="rules-help" :aria-label="t('common.learn-more')">?</button>
      </el-tooltip>
    </div>

    <div class="v-row">
      <span class="v-hint" style="margin:0" v-html="t('rules.current-layer', [rules.currentLayer])"></span>
      <el-input v-model="filterQ" :placeholder="t('rules.filter-id')" clearable style="width:220px" />
      <div class="rules-field">
        <span class="rules-field-label" id="rules-filter-state-label">{{ t('rules.filter-state-label') }}</span>
        <el-select popper-class="rules-select-popper" v-model="filterState" clearable
          :placeholder="t('rules.filter-state')" style="width:140px"
          :aria-labelledby="'rules-filter-state-label'">
          <el-option value="draft" :label="t('ro-state.draft')" />
          <el-option value="dry_run" :label="t('ro-state.dry_run')" />
          <el-option value="canary" :label="t('ro-state.canary')" />
          <el-option value="full" :label="t('ro-state.full')" />
          <el-option value="disabled" :label="t('ro-state.disabled')" />
        </el-select>
      </div>
      <el-button type="primary" @click="openNew">{{ t('rules.btn-new') }}</el-button>
    </div>

    <p class="v-empty-hint" style="margin:0 0 8px">{{ t('rules.click-to-edit') }}</p>

    <el-table ref="tableRef" :data="paginatedRules" size="small" border stripe highlight-current-row
      @row-click="onRowClick" :empty-text="t('rules.empty')">
      <el-table-column :label="t('rules.header-id')" prop="rule_id" />
      <el-table-column :label="t('rules.header-runtime')" width="90">
        <template #default="{ row }">{{ runtimeLabel(row.runtime) }}</template>
      </el-table-column>
      <el-table-column :label="t('rules.header-bind')" width="140">
        <template #default="{ row }">{{ bindLabel(row.scope) }}</template>
      </el-table-column>
      <el-table-column :label="t('rules.header-rollout')" width="90">
        <template #default="{ row }"><span class="v-tag" :class="statusCls(row.rollout_state)">{{ stateLabel(row.rollout_state) }}</span></template>
      </el-table-column>
      <el-table-column :label="t('rules.header-rev')" prop="current_revision" width="60" />
      <el-table-column :label="t('rules.header-risk')" prop="risk_score" width="60" />
      <el-table-column :label="t('rules.header-intent')" width="80">
        <template #default="{ row }">{{ intentLabel(row.intent_action) }}</template>
      </el-table-column>
      <el-table-column :label="t('rules.header-enforce')" width="100">
        <template #default="{ row }">{{ stateLabel(row.enforce_mode) }}{{ row.canary_percent ? '@' + row.canary_percent + '%' : '' }}</template>
      </el-table-column>
      <el-table-column :label="t('rules.header-async')" width="70">
        <template #default="{ row }">{{ row.is_async ? t('rules.async-yes') : '-' }}</template>
      </el-table-column>
      <el-table-column :label="t('rules.header-reason')" prop="reason_code" />
    </el-table>

    <el-pagination v-if="filteredRules.length > size" small background layout="prev, pager, next"
      v-model:current-page="page" :page-size="size" :total="filteredRules.length"
      @current-change="scrollTop" />

    <Teleport to="body">
      <Transition name="rules-slide">
        <div v-if="editorVisible" class="rules-mask" @click.self="requestClose">
          <aside class="rules-panel" @click.stop>
            <header class="rules-panel-head">
              <h2>{{ drawerTitle }}</h2>
              <button type="button" class="rules-panel-close" @click="requestClose">{{ t('common.close') }}</button>
            </header>
            <div class="rules-panel-body rules-form">

      <section class="rules-section">
        <h3 class="rules-section-title">{{ t('rules.section-basic') }}</h3>
        <div class="rules-grid">
          <div v-if="isNew" class="rules-field">
            <label class="rules-field-label" for="rules-field-id">{{ t('rules.label-id') }}</label>
            <el-input id="rules-field-id" v-model="form.rule_id" maxlength="128" />
          </div>
          <div v-if="isNew" class="rules-field">
            <span class="rules-field-label" id="rules-field-runtime-label">{{ t('rules.label-runtime') }}</span>
            <el-select popper-class="rules-select-popper" v-model="form.runtime" @change="onRuntimeChange"
              :aria-labelledby="'rules-field-runtime-label'">
              <el-option v-for="rt in layerRuntimes" :key="rt" :value="rt" :label="runtimeLabel(rt)" />
            </el-select>
          </div>
          <div class="rules-field">
            <label class="rules-field-label" for="rules-field-reason">{{ t('rules.label-reason') }}</label>
            <el-input id="rules-field-reason" v-model="form.reason" maxlength="64" :disabled="isReadOnly" />
          </div>
          <div class="rules-field">
            <span class="rules-field-label">{{ t('rules.label-risk') }}</span>
            <el-input-number v-model="form.risk" :min="0" :max="100" :disabled="isReadOnly || isDlp" controls-position="right" />
          </div>
          <div class="rules-field">
            <span class="rules-field-label" id="rules-field-intent-label">{{ t('rules.label-intent') }}</span>
            <el-select popper-class="rules-select-popper" v-model="form.intent" :disabled="isReadOnly || isAsync || isDlp"
              :aria-labelledby="'rules-field-intent-label'">
              <el-option value="deny" :label="t('rules.intent.deny')" />
              <el-option value="allow" :label="t('rules.intent.allow')" />
              <el-option value="challenge" :label="t('rules.intent.challenge')" />
              <el-option value="review" :label="t('rules.intent.review')" />
            </el-select>
          </div>
          <div v-if="showAsync" class="rules-field rules-field-check">
            <span class="rules-field-label">{{ t('rules.header-async') }}</span>
            <el-checkbox v-model="form.is_async" :disabled="isReadOnly" @change="onAsyncChange">{{ t('rules.label-async') }}</el-checkbox>
          </div>
        </div>
      </section>

      <div v-if="form.is_async" class="v-card" style="padding:12px;background:#fff;border:1px dashed #cbd5e1;margin:8px 0">
        <div class="v-row">
          <label>{{ t('rules.action-type') }}
            <el-select popper-class="rules-select-popper" v-model="asyncCfg.type" style="width:150px">
              <el-option value="kafka" label="Kafka" />
              <el-option value="webhook" label="Webhook" />
            </el-select>
          </label>
          <label v-if="asyncCfg.type === 'kafka'">{{ t('rules.topic') }}
            <el-input v-model="asyncCfg.topic" style="width:240px" /></label>
          <label v-else>{{ t('rules.webhook-url') }}
            <el-input v-model="asyncCfg.url" style="width:240px" /></label>
        </div>
        <label>{{ t('rules.msg-content') }}</label>
        <el-input v-model="asyncCfg.message" type="textarea" :rows="5" />
        <p class="v-hint">{{ t('rules.async-hint') }}</p>
        <AsyncPreview :message="asyncCfg.message" :type="asyncCfg.type"
          :topic="asyncCfg.topic" :webhook-url="asyncCfg.url" />
      </div>

      <section v-if="showBindScope" class="rules-section">
        <h3 class="rules-section-title">{{ t('rules.section-bind') }}</h3>
        <div class="rules-grid">
          <div class="rules-field">
            <span class="rules-field-label" id="rules-field-bind-label">{{ t('rules.label-bind') }}</span>
            <div class="rules-control-row">
              <el-select popper-class="rules-select-popper" v-model="form.bind_scope" :disabled="isReadOnly" @change="onBindScopeChange"
                :aria-labelledby="'rules-field-bind-label'">
                <el-option v-for="o in bindScopeOptions" :key="o.value" :value="o.value" :label="o.label" />
              </el-select>
              <el-tooltip placement="top" :show-after="200" :z-index="4200" popper-class="rules-help-popper">
                <template #content><span v-html="t('gw.scope-hint')"></span></template>
                <button type="button" class="rules-help" :aria-label="t('common.learn-more')">?</button>
              </el-tooltip>
            </div>
          </div>
          <div v-if="isPrompt" class="rules-field">
            <span class="rules-field-label" id="rules-field-roles-label">{{ t('rules.label-roles') }}</span>
            <el-select popper-class="rules-select-popper" v-model="form.roles" multiple clearable
              collapse-tags collapse-tags-tooltip
              :disabled="isReadOnly" :placeholder="t('rules.placeholder-roles')"
              :aria-labelledby="'rules-field-roles-label'" @change="rules.markDirty">
              <el-option value="input" label="input" />
              <el-option value="output" label="output" />
              <el-option value="tool_call" label="tool_call" />
            </el-select>
          </div>
          <div v-if="showToolNames" class="rules-field">
            <span class="rules-field-label" id="rules-field-tools-label">{{ t('rules.label-tools') }}</span>
            <el-select popper-class="rules-select-popper" v-model="toolSelection"
              multiple filterable allow-create default-first-option collapse-tags collapse-tags-tooltip
              :disabled="isReadOnly" :placeholder="t('rules.placeholder-tools')"
              :aria-labelledby="'rules-field-tools-label'"
              @change="rules.markDirty">
              <el-option v-for="id in toolOptions" :key="id" :value="id" :label="id" />
            </el-select>
          </div>
          <div v-if="showToolNames" class="rules-field">
            <span class="rules-field-label" id="rules-field-mcp-label">{{ t('rules.label-mcp') }}</span>
            <el-select popper-class="rules-select-popper" v-model="mcpSelection"
              multiple filterable allow-create default-first-option collapse-tags collapse-tags-tooltip
              :disabled="isReadOnly" :placeholder="t('rules.placeholder-mcp')"
              :aria-labelledby="'rules-field-mcp-label'"
              @change="rules.markDirty">
              <el-option v-for="id in mcpOptions" :key="id" :value="id" :label="id" />
            </el-select>
          </div>
          <div v-if="showAppIds" class="rules-field">
            <span class="rules-field-label" id="rules-field-apps-label">{{ t('rules.label-apps') }}</span>
            <el-select popper-class="rules-select-popper" v-model="appIdSelection"
              multiple filterable collapse-tags collapse-tags-tooltip
              :disabled="isReadOnly" :placeholder="t('rules.placeholder-app-ids')"
              :aria-labelledby="'rules-field-apps-label'"
              @change="rules.markDirty">
              <el-option v-for="o in appIdOptions" :key="o.id" :value="o.id" :label="o.label" />
            </el-select>
          </div>
        </div>
      </section>

      <section class="rules-section">
        <h3 class="rules-section-title rules-control-row">
          {{ t('rules.section-body') }}
          <el-tooltip v-if="bodyHint" placement="top" :show-after="200" :z-index="4200" popper-class="rules-help-popper">
            <template #content><span v-html="bodyHint"></span></template>
            <button type="button" class="rules-help" :aria-label="t('common.learn-more')">?</button>
          </el-tooltip>
        </h3>
      <div v-if="isScript" class="rules-grid">
        <div class="rules-field">
          <span class="rules-field-label" id="rules-field-editor-label">{{ t('rules.editor-mode') }}</span>
          <el-select popper-class="rules-select-popper" v-model="form.editor_mode" :disabled="isReadOnly" @change="onEditorModeChange"
            :aria-labelledby="'rules-field-editor-label'">
            <el-option value="simple" :label="t('rules.editor-simple')" />
            <el-option value="advanced" :label="t('rules.editor-advanced')" />
          </el-select>
        </div>
      </div>


      <div v-if="isScript && form.editor_mode === 'simple'">
        <p class="v-hint">{{ t('rules.condition-hint') }}</p>
        <div v-for="(leaf, i) in conditionLeaves" :key="i" class="v-row" style="background:#fff;padding:6px;border-radius:4px">
          <template v-if="leaf.type === 'list_match'">
            <span>{{ t('rules.cond-list') }}</span>
            <el-select popper-class="rules-select-popper" v-model="leaf.list_name" size="small" style="width:160px">
              <el-option v-for="n in listCatalog" :key="n" :value="n" :label="n" />
            </el-select>
            <span>{{ t('rules.cond-match') }}</span>
            <el-select popper-class="rules-select-popper" v-model="leaf.value_source" size="small" style="width:140px">
              <el-option value="content" label="content" />
              <el-option v-for="v in varOptions" :key="v" :value="v" :label="v" />
            </el-select>
          </template>
          <template v-else>
            <span>{{ t('rules.cond-cum') }}</span>
            <el-select popper-class="rules-select-popper" v-model="leaf.cumulative_name" size="small" style="width:160px">
              <el-option v-for="n in cumNames" :key="n" :value="n" :label="n" />
            </el-select>
            <el-select popper-class="rules-select-popper" v-model="leaf.compare" size="small" style="width:80px">
              <el-option value="gte" label="≥" /><el-option value="gt" label=">" />
              <el-option value="lte" label="≤" /><el-option value="lt" label="<" /><el-option value="eq" label="=" />
            </el-select>
            <el-input-number v-model="leaf.threshold" :min="1" size="small" style="width:110px" />
          </template>
          <el-button size="small" link type="danger" @click="conditionLeaves.splice(i,1)">{{ t('common.delete') }}</el-button>
        </div>
        <div class="v-row">
          <el-button size="small" @click="addListCond">{{ t('rules.btn-add-list-cond') }}</el-button>
          <el-button size="small" @click="addCumCond">{{ t('rules.btn-add-cum-cond') }}</el-button>
        </div>
      </div>

      <div v-if="isEdgeDsl && form.editor_mode === 'simple'" style="margin-bottom:8px">
        <div class="v-row">
          <label>{{ t('edge.list-type') }}
            <el-select popper-class="rules-select-popper" v-model="edgeBody.list_type" style="width:180px">
              <el-option value="deny" :label="t('edge.list-type.deny')" />
              <el-option value="allow" :label="t('edge.list-type.allow')" />
            </el-select>
          </label>
        </div>
        <label>{{ t('edge.keywords-label') }}</label>
        <el-input v-model="edgeBody.keywordsText" type="textarea" :rows="5" />
      </div>

      <div v-if="isDlp && form.editor_mode === 'simple'" style="margin-bottom:8px">
        <div class="v-row">
          <label>{{ t('dlp.entity-type') }}
            <el-select popper-class="rules-select-popper" v-model="dlpBody.entity_type" style="width:180px">
              <el-option value="phone_cn" :label="t('dlp.phone-cn')" />
              <el-option value="idcard_cn" :label="t('dlp.idcard-cn')" />
              <el-option value="email" :label="t('dlp.email')" />
              <el-option value="bank_card_cn" :label="t('dlp.bank-card-cn')" />
              <el-option value="custom_regex" :label="t('dlp.custom-regex')" />
            </el-select>
          </label>
          <label>{{ t('dlp.priority') }} <el-input-number v-model="dlpBody.priority" style="width:100px" /></label>
        </div>
        <label v-if="dlpBody.entity_type === 'custom_regex'">{{ t('dlp.pattern-label') }}</label>
        <el-input v-if="dlpBody.entity_type === 'custom_regex'" v-model="dlpBody.pattern" />
        <label>{{ t('dlp.mask-template') }}</label>
        <el-input v-model="dlpBody.mask_template" :placeholder="t('dlp.placeholder-mask')" />
        <DlpRegexTest v-if="dlpBody.entity_type === 'custom_regex'" :initial-pattern="dlpBody.pattern" />
      </div>

      <div v-if="showBodyTextarea" style="margin-bottom:4px">
        <ScriptEditor
          ref="scriptEditorRef"
          v-model="form.body"
          :language="editorLanguage"
          :completion-sources="completionSources"
          :lint-fn="lintFn"
          :read-only="isReadOnly"
          max-height="360px"
          @save="onSaveShortcut"
        />
        <div class="v-row" style="margin-top:4px">
          <span class="v-hint" style="margin:0;font-size:11px;color:#94a3b8">{{ t('editor.save-hint') }}</span>
        </div>
      </div>

      <div v-if="showValidate" class="v-row" style="margin-top:8px">
        <el-button :disabled="isReadOnly" @click="validateScript">{{ t('rules.btn-validate') }}</el-button>
        <span class="v-hint" style="margin:0" :style="validateStyle">{{ validateMsg }}</span>
      </div>

      <div v-if="showSimulate" class="v-row" style="margin-top:8px">
        <el-checkbox v-model="enableSimulate" :disabled="isReadOnly">{{ t('rules.enable-simulate') }}</el-checkbox>
      </div>
      <RuleSimulate v-if="enableSimulate && showSimulate"
        :rule-id="selectedRuleId || form.rule_id"
        :layer="effectiveLayer()"
        :runtime="form.runtime"
        :body="form.body"
        :scope="buildScope()"
        :intent="form.intent"
        :risk="form.risk"
        :reason="form.reason"
        :editor-mode="form.editor_mode"
        :condition="readConditionPayload()"
        :bundle-id="session.bundleId"
      />
      </section>

            </div>
            <footer class="rules-panel-foot">
              <el-button v-if="(!editMeta && isNew) || (editMeta && editMeta.rollout_state !== 'disabled' && !inExecutionPlane(editMeta.rollout_state))" type="primary" :loading="saving" @click="saveWithDiff">{{ isNew ? t('rules.btn-create') : t('rules.btn-save') }}</el-button>
              <el-button v-if="!isNew && editMeta?.rollout_state === 'draft'" @click="activate">{{ t('rules.btn-activate') }}</el-button>
              <el-button v-if="!isNew && editMeta && editMeta.rollout_state !== 'disabled'" type="danger" @click="disable">{{ t('rules.btn-disable') }}</el-button>
              <el-button v-if="!isNew && editMeta?.rollout_state === 'disabled'" @click="recover">{{ t('rules.btn-enable') }}</el-button>
            </footer>
          </aside>
        </div>
      </Transition>
    </Teleport>

    <DiffConfirm ref="diffConfirmRef" :old-text="previousBody" :new-text="form.body"
      @confirm="doSave" @cancel="cancelSave" />
  </div>
</template>

<script setup lang="ts">
import { ref, reactive, computed, onMounted, onUnmounted, watch, shallowRef, nextTick } from 'vue';
import { useI18n } from 'vue-i18n';
import { ElMessageBox } from 'element-plus';
import { useFeedbackStore } from '@/stores/feedback';
import { useRulesStore, LAYER_RUNTIMES } from '@/stores/rules';
import { useSessionStore } from '@/stores/session';
import { admin } from '@/api/client';
import { field, ruleStatusTagClass, inExecutionPlane } from '@/utils/format';
import ScriptEditor from '@/components/ScriptEditor.vue';
import AsyncPreview from '@/components/AsyncPreview.vue';
import DiffConfirm from '@/components/DiffConfirm.vue';
import RuleSimulate from '@/components/RuleSimulate.vue';
import DlpRegexTest from '@/components/DlpRegexTest.vue';
import { buildCompletionSources, runLint, type ScriptCompletionContext, type LintContext } from '@/utils/scriptAssist';
import type { Diagnostic } from '@codemirror/lint';
import type { EditorView } from '@codemirror/view';

const { t } = useI18n();
const feedback = useFeedbackStore();
const rules = useRulesStore();
const session = useSessionStore();

const BUILTIN_PROMPT_RULE_IDS = new Set([
  'prompt-violent', 'prompt-illegal', 'prompt-sexual', 'prompt-pii', 'prompt-self-harm',
  'prompt-unethical', 'prompt-political', 'prompt-copyright', 'prompt-jailbreak', 'prompt-agent'
]);
const JUDGE_BODY_DEFAULT = JSON.stringify({
  version: 1,
  mode: 'judge',
  criterion: '',
  threshold: 0.5,
  on_error: 'fail_open',
  enforcement_ready: false
}, null, 2);
const isBuiltinPromptRule = computed(() => BUILTIN_PROMPT_RULE_IDS.has(String(form.rule_id || '').trim()));
function promptDefaultBody(ruleId: string): string {
  return BUILTIN_PROMPT_RULE_IDS.has(String(ruleId || '').trim()) ? t('rules.prompt-default') : JUDGE_BODY_DEFAULT;
}

const page = ref(1);
const size = ref(50);
const total = ref(0);
const ruleList = ref<any[]>([]);
const filterQ = ref('');
const filterState = ref('');
const filteredRules = computed(() => {
  const q = filterQ.value.trim().toLowerCase();
  const st = filterState.value;
  return ruleList.value.filter((r: any) => {
    if (st && (r.rollout_state || 'draft') !== st) return false;
    if (!q) return true;
    const id = String(r.rule_id || '').toLowerCase();
    const reason = String(r.reason_code || '').toLowerCase();
    return id.includes(q) || reason.includes(q);
  });
});
const paginatedRules = computed(() => filteredRules.value.slice((page.value - 1) * size.value, page.value * size.value));
const tableRef = ref();
const editorVisible = ref(false);
const isNew = ref(false);
const selectedRuleId = ref<string | null>(null);
const drawerTitle = computed(() => {
  if (isNew.value) return t('rules.edit-title-new');
  return selectedRuleId.value
    ? `${t('rules.edit-title-edit')}  ${selectedRuleId.value}`
    : t('rules.edit-title-edit');
});
const editMeta = ref<any>(null);
const saving = ref(false);
const listCatalog = ref<string[]>([]);
const appIdCatalog = ref<{ id: string; label: string }[]>([]);
const toolCatalog = ref<string[]>([]);
const mcpCatalog = ref<string[]>([]);
const cumNames = ref<string[]>([]);
const conditionLeaves = ref<any[]>([]);
const validateMsg = ref('');
const validateOk = ref<boolean | null>(null);
const scriptEditorRef = shallowRef<InstanceType<typeof ScriptEditor> | null>(null);
const diffConfirmRef = shallowRef<InstanceType<typeof DiffConfirm> | null>(null);
const previousBody = ref('');
const enableSimulate = ref(false);

const form = reactive<any>({
  rule_id: '', runtime: 'groovy', reason: '', risk: 100, intent: 'deny',
  is_async: false, bind_scope: 'global', bind_tools: '', bind_mcp_servers: '', bind_app_ids: '', roles: [],
  editor_mode: 'simple', body: ''
});
const asyncCfg = reactive<any>({ type: 'kafka', topic: '', url: '', message: '' });
const edgeBody = reactive<any>({ list_type: 'deny', keywordsText: '' });
const dlpBody = reactive<any>({ entity_type: 'phone_cn', priority: 0, pattern: '', mask_template: '' });

const layerRuntimes = computed(() => LAYER_RUNTIMES[rules.currentLayer] || []);
const isPrompt = computed(() => form.runtime === 'prompt');
const isScript = computed(() => form.runtime === 'groovy' || form.runtime === 'lua');
const isEdgeDsl = computed(() => form.runtime === 'lua-dsl');
const isDlp = computed(() => form.runtime === 'dlp-dsl');
const bodyHint = computed(() => {
  const r = form.runtime;
  if (r === 'groovy') return t('hint.groovy');
  if (r === 'lua') return t('hint.lua');
  if (isPrompt.value) return isBuiltinPromptRule.value ? t('hint.prompt') : t('hint.prompt-judge');
  if (isEdgeDsl.value) return t('hint.edge-dsl');
  if (isDlp.value) return t('hint.dlp-dsl');
  if (r === 'landlock') return t('hint.landlock');
  if (r === 'gvisor') return t('hint.gvisor');
  return '';
});
const isKernel = computed(() => ['falco', 'landlock', 'gvisor'].includes(form.runtime));
const isFalco = computed(() => form.runtime === 'falco');
const isEdgeForm = computed(() => isEdgeDsl.value || isDlp.value);
const isAsync = computed(() => !!form.is_async);
const showAsync = computed(() => rules.currentLayer === 'cloud' && (form.runtime === 'groovy' || form.runtime === 'prompt'));
const showBindScope = computed(() => ['lua', 'groovy', 'prompt'].includes(form.runtime) || isEdgeForm.value || isFalco.value);
const showValidate = computed(() => isScript.value || isEdgeDsl.value || isDlp.value);
const showBodyTextarea = computed(() => !((isScript.value || isEdgeDsl.value || isDlp.value) && form.editor_mode === 'simple'));
const showSimulate = computed(() => (rules.currentLayer === 'cloud' || isNew.value) && (isScript.value || isPrompt.value));
const varOptions = computed(() => rules.contextVars.map((v: any) => 'var:' + v.logical).filter(Boolean));
const validateStyle = computed(() => ({ color: validateOk.value === false ? '#991b1b' : (validateOk.value ? '#166534' : '#64748b') }));
const bindScopeOptions = computed(() => {
  if (isEdgeForm.value) return [{ value: 'global', label: t('gw.scope.edge-global') }, { value: 'service', label: t('gw.scope.edge-service') }];
  if (isFalco.value) return [{ value: 'global', label: t('gw.scope.global') }, { value: 'service', label: t('gw.scope.service') }];
  return [{ value: 'global', label: t('gw.scope.global') }, { value: 'tool', label: t('gw.scope.tool') }, { value: 'service', label: t('gw.scope.service') }];
});
const isReadOnly = computed(() => !isNew.value && editMeta.value?.rollout_state === 'disabled');
const showToolNames = computed(() => !isEdgeForm.value && form.bind_scope === 'tool');
const showAppIds = computed(() => form.bind_scope === 'service' || (!isEdgeForm.value && form.bind_scope === 'tool'));
function csvSelection(key: 'bind_tools' | 'bind_mcp_servers' | 'bind_app_ids') {
  return computed<string[]>({
    get() {
      return String(form[key] || '').split(',').map(s => s.trim()).filter(Boolean);
    },
    set(ids: string[]) {
      form[key] = ids.map(s => s.trim()).filter(Boolean).join(', ');
    }
  });
}
const toolSelection = csvSelection('bind_tools');
const mcpSelection = csvSelection('bind_mcp_servers');
const appIdSelection = csvSelection('bind_app_ids');
const toolOptions = computed(() => mergeOptions(toolCatalog.value, toolSelection.value));
const mcpOptions = computed(() => mergeOptions(mcpCatalog.value, mcpSelection.value));
const appIdOptions = computed(() => {
  const byId = new Map(appIdCatalog.value.map(o => [o.id, o]));
  for (const id of appIdSelection.value) {
    if (!byId.has(id)) byId.set(id, { id, label: id });
  }
  return [...byId.values()];
});

const editorLanguage = computed(() => {
  if (form.runtime === 'groovy') return 'groovy' as const;
  if (form.runtime === 'lua') return 'lua' as const;
  if (form.runtime === 'prompt') return isBuiltinPromptRule.value ? 'prompt' as const : 'json' as const;
  if (['lua-dsl', 'dlp-dsl', 'falco', 'landlock', 'gvisor'].includes(form.runtime)) return 'json' as const;
  return 'groovy' as const;
});

const scriptCompletionCtx = computed<ScriptCompletionContext>(() => ({
  runtime: editorLanguage.value,
  listNames: listCatalog.value,
  cumNames: cumNames.value,
  contextVars: rules.contextVars.map((v: any) => v.logical).filter(Boolean)
}));

const completionSources = computed(() => buildCompletionSources(scriptCompletionCtx.value));

const lintCtx = computed<LintContext>(() => ({
  runtime: editorLanguage.value,
  layer: effectiveLayer(),
  listNames: listCatalog.value,
  cumNames: cumNames.value,
  contextVars: rules.contextVars.map((v: any) => v.logical).filter(Boolean)
}));

const lintFn = computed<((view: EditorView) => Diagnostic[]) | null>(() => {
  if (!showValidate.value || form.editor_mode === 'simple') return null;
  return (view: EditorView) => {
    runLint(view, lintCtx.value).then(diags => {
      // trigger re-render
    });
    return [];
  };
});

function syncTableHighlight() {
  const row = selectedRuleId.value
    ? ruleList.value.find((r: any) => r.rule_id === selectedRuleId.value)
    : undefined;
  tableRef.value?.setCurrentRow(row);
}

function closeDrawer() {
  editorVisible.value = false;
  rules.resetDirty();
}

const unsavedConfirming = ref(false);

async function confirmLeaveUnsaved(): Promise<boolean> {
  if (unsavedConfirming.value) return false;
  unsavedConfirming.value = true;
  try {
    await ElMessageBox.confirm(t('rules.confirm-unsaved'), {
      type: 'warning',
      closeOnClickModal: false,
    });
    return true;
  } catch {
    return false;
  } finally {
    unsavedConfirming.value = false;
  }
}

function requestClose() {
  if (!rules.ruleFormDirty) {
    closeDrawer();
    return;
  }
  void confirmLeaveUnsaved().then((ok) => { if (ok) closeDrawer(); });
}

function onEsc(e: KeyboardEvent) {
  if (e.key !== 'Escape') return;
  if (unsavedConfirming.value) return;
  requestClose();
}

function scrollTop() { document.querySelector('.v-scroll')?.scrollTo(0, 0); }
function statusCls(st: string) { return ruleStatusTagClass(st); }
function loc(key: string, fallback: string): string {
  const s = String(t(key));
  return s === key ? fallback : s;
}
function runtimeLabel(rt: string): string {
  return loc('rules.runtime-' + rt, rt || '-');
}
function intentLabel(v: string): string {
  const intent = v || 'deny';
  return loc('rules.intent-' + intent, intent);
}
function stateLabel(st: string): string {
  const s = st || 'draft';
  return loc('ro-state.' + s, s);
}
function stateName(st: string): string {
  return stateLabel(st);
}
function bindLabel(scope: any): string {
  const s = scope || {};
  const bs = field(s, 'bind_scope', 'bindScope') || 'global';
  const kind = loc('rules.bind-' + bs, bs);
  const roles = Array.isArray(s.roles) && s.roles.length ? ` [${s.roles.join(', ')}]` : '';
  const ref = field(s, 'bind_ref', 'bindRef') || {};
  if (bs === 'tool') {
    const toolsArr = field(ref, 'tool_names', 'toolNames');
    const idsArr = field(ref, 'app_ids', 'appIds');
    const tools = Array.isArray(toolsArr) ? toolsArr.join(', ') : '';
    const ids = Array.isArray(idsArr) ? idsArr.join(', ') : '';
    if (tools || ids) return kind + (tools ? ': ' + tools : '') + (ids ? ' [' + ids + ']' : '') + roles;
    return kind + roles;
  }
  if (bs === 'service') {
    const idsArr = field(ref, 'app_ids', 'appIds');
    const ids = Array.isArray(idsArr) ? idsArr.join(', ') : '';
    return (ids ? kind + ': ' + ids : kind) + roles;
  }
  return kind + roles;
}
function effectiveLayer(): string {
  if (rules.currentLayer === 'kernel') return form.runtime === 'falco' ? 'falco' : 'sandbox';
  return rules.currentLayer;
}
function defaultBody(layer: string, runtime: string, ruleId = ''): string {
  if (runtime === 'groovy') return "def decide(ctx) {\n  return ctx.listMatch('deny_keyword')\n}";
  if (runtime === 'lua') return "function decide(ctx)\n  return listMatch('deny_keyword', ctx.content)\nend";
  if (runtime === 'prompt') return promptDefaultBody(ruleId);
  if (runtime === 'lua-dsl') return JSON.stringify({ list_type: 'deny', keywords: [] }, null, 2);
  if (runtime === 'dlp-dsl') return JSON.stringify({ entity_type: 'phone_cn', priority: 0, dry_run: false }, null, 2);
  if (runtime === 'falco') return JSON.stringify({ condition: 'evt.num > 0', output: 'Falco rule triggered', priority: 'WARNING', tags: [] }, null, 2);
  if (runtime === 'landlock') return JSON.stringify({ tool_name: 'read_file', read_paths: ['/tmp/data/*'], write_paths: [], exec_paths: ['/usr/bin/cat'] }, null, 2);
  if (runtime === 'gvisor') return JSON.stringify({ runsc_path: '/usr/local/bin/runsc', rootfs_path: '/opt/virbius/rootfs', min_warm: 2 }, null, 2);
  return '';
}

function mergeOptions(catalog: string[], selected: string[]) {
  return [...new Set([...catalog, ...selected])].sort((a, b) => a.localeCompare(b));
}

async function loadTools() {
  try {
    const list = await admin<any[]>('/tools');
    const ids = (list || [])
      .map((row: any) => String(field(row, 'tool_name', 'toolName') || '').trim())
      .filter(Boolean);
    toolCatalog.value = [...new Set(ids)].sort((a, b) => a.localeCompare(b));
  } catch { /* ignore */ }
}

async function loadMcpServers() {
  try {
    const data = await admin<any>('/trace/search?limit=200');
    const rows = Array.isArray(data) ? data : (data?.items || []);
    const ids: string[] = [];
    for (const row of rows) {
      const id = String(field(row, 'upstream_name', 'upstreamName') || '').trim();
      if (id) ids.push(id);
    }
    mcpCatalog.value = [...new Set(ids)].sort((a, b) => a.localeCompare(b));
  } catch { /* ignore */ }
}

async function loadAppIds() {
  try {
    const list = await admin<any[]>('/licenses/list');
    const seen = new Set<string>();
    const rows: { id: string; label: string }[] = [];
    for (const l of list || []) {
      const id = String(field(l, 'app_id', 'appId') || '').trim();
      if (!id || seen.has(id)) continue;
      seen.add(id);
      const name = String(field(l, 'agent_name', 'agentName') || '').trim();
      rows.push({ id, label: name && name !== id ? id + ' · ' + name : id });
    }
    rows.sort((a, b) => a.id.localeCompare(b.id));
    appIdCatalog.value = rows;
  } catch { /* ignore */ }
}

async function loadListsAndCums() {
  try {
    const data = await admin<any>('/lists');
    listCatalog.value = (data.lists || []).map((x: any) => field(x, 'list_name', 'listName')).filter(Boolean).sort();
  } catch { /* ignore */ }
  try {
    const data = await admin<any>('/cumulatives');
    const rows = Array.isArray(data) ? data : (data?.rows || []);
    cumNames.value = rows.map((c: any) => field(c, 'cumulative_name', 'cumulativeName')).filter(Boolean);
  } catch { /* ignore */ }
}

async function loadRules() {
  try {
    let r: any[];
    if (rules.currentLayer === 'kernel') {
      const [f, s] = await Promise.all([admin('/rules?layer=falco'), admin('/rules?layer=sandbox')]);
      r = [...f, ...s];
    } else {
      r = await admin('/rules?layer=' + encodeURIComponent(rules.currentLayer));
    }
    ruleList.value = r; total.value = r.length; page.value = 1;
  } catch (e: any) { feedback.log(e.message, 'err'); }
}

async function onRowClick(row: any) {
  if (rules.ruleFormDirty && !(await confirmLeaveUnsaved())) return;
  await selectRule(row.rule_id);
}

function resetEditor() {
  Object.assign(form, { rule_id: '', runtime: layerRuntimes.value[0], reason: '', risk: 100, intent: 'deny', is_async: false, bind_scope: 'global', bind_tools: '', bind_mcp_servers: '', bind_app_ids: '', roles: [], editor_mode: 'simple', body: '' });
  Object.assign(asyncCfg, { type: 'kafka', topic: '', url: '', message: '' });
  Object.assign(edgeBody, { list_type: 'deny', keywordsText: '' });
  Object.assign(dlpBody, { entity_type: 'phone_cn', priority: 0, pattern: '', mask_template: '' });
  conditionLeaves.value = [];
  validateMsg.value = ''; validateOk.value = null;
  previousBody.value = '';
  enableSimulate.value = false;
}

function openNew() {
  if (rules.ruleFormDirty) {
    void confirmLeaveUnsaved().then((ok) => { if (ok) doOpenNew(); });
  } else doOpenNew();
}
function doOpenNew() {
  isNew.value = true; selectedRuleId.value = null; editMeta.value = { layer: rules.currentLayer, rollout_state: 'draft' };
  resetEditor();
  form.runtime = layerRuntimes.value[0];
  form.body = defaultBody(rules.currentLayer, form.runtime, form.rule_id);
  if (isScript.value) {
    form.editor_mode = 'simple';
    conditionLeaves.value = [{ type: 'list_match', list_name: listCatalog.value[0] || 'deny_keyword', value_source: 'content' }];
  } else {
    form.editor_mode = 'advanced';
  }
  editorVisible.value = true;
  rules.resetDirty();
}

function loadBindUiFromScope(scope: any) {
  const s = scope || {};
  let bs = s.bind_scope || 'global';
  if (isEdgeForm.value && bs === 'tool') bs = 'global';
  if (isFalco.value && bs === 'tool') bs = 'global';
  form.bind_scope = bs;
  form.roles = Array.isArray(s.roles) ? [...s.roles] : [];
  const ref = s.bind_ref || {};
  form.bind_tools = Array.isArray(ref.tool_names) ? ref.tool_names.join(', ') : '';
  form.bind_mcp_servers = Array.isArray(ref.mcp_servers) ? ref.mcp_servers.join(', ') : '';
  form.bind_app_ids = Array.isArray(ref.app_ids) ? ref.app_ids.join(', ') : '';
}

async function selectRule(ruleId: string) {
  try {
    const r = await admin<any>('/rules/' + encodeURIComponent(ruleId));
    isNew.value = false; selectedRuleId.value = ruleId; form.rule_id = ruleId; editMeta.value = r;
    form.reason = r.reason_code || ''; form.risk = r.risk_score ?? 100; form.intent = r.intent_action || 'deny';
    form.is_async = !!r.is_async;
    loadAsyncCfg(r.async_action_config);
    form.runtime = r.runtime;
    const body = r.body;
    form.body = typeof body === 'string' ? body : JSON.stringify(body, null, 2);
    previousBody.value = form.body;
    form.editor_mode = 'advanced';
    conditionLeaves.value = [];
    if (isEdgeDsl.value) {
      const obj = (typeof body === 'object' && body) ? body : (() => { try { return JSON.parse(form.body); } catch { return null; } })();
      if (obj && (obj.list_type === 'deny' || obj.list_type === 'allow')) {
        form.editor_mode = 'simple'; edgeBody.list_type = obj.list_type;
        edgeBody.keywordsText = Array.isArray(obj.keywords) ? obj.keywords.join('\n') : '';
      }
    } else if (isDlp.value) {
      const obj = (typeof body === 'object' && body) ? body : (() => { try { return JSON.parse(form.body); } catch { return null; } })();
      if (obj && obj.entity_type) {
        form.editor_mode = 'simple';
        dlpBody.entity_type = obj.entity_type; dlpBody.priority = obj.priority ?? 0;
        dlpBody.pattern = obj.pattern || ''; dlpBody.mask_template = obj.mask_template || '';
      }
    } else if (isScript.value) {
      try {
        const parsed = await admin<any>('/rules/parse-condition', { method: 'POST', body: JSON.stringify({ layer: r.layer, runtime: r.runtime, script: form.body }) });
        if (parsed.parseable && parsed.condition) {
          form.editor_mode = 'simple';
          const c = parsed.condition;
          conditionLeaves.value = c.op === 'and' && Array.isArray(c.children) ? c.children.map((x: any) => ({ ...x })) : [c];
        }
      } catch { /* ignore */ }
    }
    loadBindUiFromScope(r.scope || {});
    editorVisible.value = true;
    rules.resetDirty();
  } catch (e: any) { feedback.log(e.message, 'err'); }
}

function loadAsyncCfg(jsonStr: string) {
  Object.assign(asyncCfg, { type: 'kafka', topic: '', url: '', message: '' });
  if (!jsonStr) return;
  try {
    const cfg = JSON.parse(jsonStr);
    asyncCfg.type = cfg.type === 'webhook' ? 'webhook' : 'kafka';
    if (asyncCfg.type === 'webhook') { asyncCfg.url = cfg.url || ''; asyncCfg.message = cfg.body ? JSON.stringify(cfg.body, null, 2) : ''; }
    else { asyncCfg.topic = cfg.topic || ''; asyncCfg.message = cfg.message ? JSON.stringify(cfg.message, null, 2) : ''; }
  } catch { /* ignore */ }
}

watch(() => form.rule_id, (id, oldId) => {
  if (!isNew.value || !isPrompt.value) return;
  const oldDefault = promptDefaultBody(oldId || '');
  const nextDefault = promptDefaultBody(id || '');
  if (form.body === oldDefault && oldDefault !== nextDefault) {
    form.body = nextDefault;
    rules.markDirty();
  }
});

function onRuntimeChange() {
  form.body = defaultBody(rules.currentLayer, form.runtime, form.rule_id);
  if (isScript.value) { form.editor_mode = 'simple'; conditionLeaves.value = [{ type: 'list_match', list_name: listCatalog.value[0] || 'deny_keyword', value_source: 'content' }]; }
  else if (isEdgeDsl.value) { form.editor_mode = 'simple'; edgeBody.list_type = 'deny'; edgeBody.keywordsText = ''; }
  else if (isDlp.value) { form.editor_mode = 'simple'; }
  else form.editor_mode = 'advanced';
  rules.markDirty();
}
function onAsyncChange() { if (isAsync.value) form.intent = 'allow'; rules.markDirty(); }
function onBindScopeChange() { rules.markDirty(); }
function onEditorModeChange() { rules.markDirty(); }
function addListCond() { conditionLeaves.value.push({ type: 'list_match', list_name: listCatalog.value[0] || 'deny_keyword', value_source: 'content' }); rules.markDirty(); }
function addCumCond() { conditionLeaves.value.push({ type: 'cumulative', cumulative_name: cumNames.value[0] || 'user_req_1h', compare: 'gte', threshold: 120 }); rules.markDirty(); }

function edgeBodyFromForm(): any {
  const kws = edgeBody.keywordsText.split(/[\n,，]/).map((s: string) => s.trim()).filter(Boolean);
  return { list_type: edgeBody.list_type, keywords: kws };
}
function dlpBodyFromForm(): any {
  const out: any = { entity_type: dlpBody.entity_type, priority: dlpBody.priority ?? 0, dry_run: false };
  if (dlpBody.entity_type === 'custom_regex' && dlpBody.pattern) out.pattern = dlpBody.pattern;
  if (dlpBody.mask_template) out.mask_template = dlpBody.mask_template;
  return out;
}
function buildAsyncCfg(): string | null {
  if (!form.is_async) return null;
  let message: any = asyncCfg.message.trim();
  try { message = JSON.parse(message); } catch { /* keep string */ }
  const cfg: any = { type: asyncCfg.type };
  if (asyncCfg.type === 'kafka') { if (asyncCfg.topic) cfg.topic = asyncCfg.topic; cfg.message = message || {}; }
  else { if (asyncCfg.url) cfg.url = asyncCfg.url; cfg.body = message || {}; }
  return JSON.stringify(cfg);
}
function buildScope(): any {
  if (isEdgeForm.value && form.bind_scope === 'tool') return { bind_scope: 'global' };
  if (isFalco.value && form.bind_scope === 'tool') return { bind_scope: 'global' };
  const scope: any = { bind_scope: form.bind_scope };
  const ref: any = {};
  if (form.bind_scope === 'tool') {
    const tools = String(form.bind_tools || '').split(',').map(s => s.trim()).filter(Boolean);
    if (tools.length) ref.tool_names = tools;
    const upstreams = String(form.bind_mcp_servers || '').split(',').map(s => s.trim()).filter(Boolean);
    if (upstreams.length) ref.mcp_servers = upstreams;
    const ids = String(form.bind_app_ids || '').split(',').map(s => s.trim()).filter(Boolean);
    if (ids.length) ref.app_ids = ids;
  } else if (form.bind_scope === 'service') {
    const ids = String(form.bind_app_ids || '').split(',').map(s => s.trim()).filter(Boolean);
    if (ids.length) ref.app_ids = ids;
  }
  if (Object.keys(ref).length) scope.bind_ref = ref;
  if (isPrompt.value && Array.isArray(form.roles) && form.roles.length) scope.roles = [...form.roles];
  return scope;
}
function readConditionPayload(): any {
  if (!conditionLeaves.value.length) return null;
  if (conditionLeaves.value.length === 1) return { ...conditionLeaves.value[0] };
  return { op: 'and', children: conditionLeaves.value.map(c => ({ ...c })) };
}

async function resolveBodyForSave(): Promise<any> {
  if (isPrompt.value) { try { return JSON.parse(form.body); } catch { return form.body; } }
  if (isEdgeDsl.value) { return form.editor_mode === 'simple' ? edgeBodyFromForm() : JSON.parse(form.body); }
  if (isDlp.value) { return form.editor_mode === 'simple' ? dlpBodyFromForm() : JSON.parse(form.body); }
  if (isKernel.value) { return JSON.parse(form.body); }
  if (form.editor_mode === 'simple' && conditionLeaves.value.length) {
    const data = await admin<any>('/rules/compile-condition', { method: 'POST', body: JSON.stringify({ layer: effectiveLayer(), runtime: form.runtime, condition: readConditionPayload() }) });
    return data.script;
  }
  try { return JSON.parse(form.body); } catch { return form.body; }
}

async function validateScript() {
  try {
    const body = await resolveBodyForSave();
    const data = await admin<any>('/rules/validate-script', { method: 'POST', body: JSON.stringify({ rule_id: form.rule_id.trim(), layer: effectiveLayer(), runtime: form.runtime, body }) });
    validateOk.value = !!data.valid;
    const warns = data.warnings || [];
    validateMsg.value = data.valid ? (warns.length ? t('rules.valid-pass-with-warn', [warns.join('; ')]) : t('rules.valid-pass')) : t('rules.valid-fail', [(data.errors || []).join('; ')]);
  } catch (e: any) { validateOk.value = false; validateMsg.value = e.message; }
}

function onSaveShortcut() {
  saveWithDiff();
}

function saveWithDiff() {
  if (editMeta.value && editMeta.value.rollout_state === 'disabled') { feedback.log(t('rules.disabled-cant-edit'), 'warn'); return; }
  if (editMeta.value && inExecutionPlane(editMeta.value.rollout_state)) { feedback.log(t('rules.running-cant-edit', [stateName(editMeta.value.rollout_state)]), 'warn'); return; }
  if (previousBody.value && form.body !== previousBody.value) {
    diffConfirmRef.value?.open();
  } else {
    doSave();
  }
}

function cancelSave() { /* user cancelled */ }

async function doSave() {
  const ruleId = isNew.value ? form.rule_id.trim() : selectedRuleId.value;
  if (!ruleId) { feedback.log(t('rules.id-required'), 'warn'); return; }
  const layer = isNew.value ? effectiveLayer() : editMeta.value.layer;
  const runtime = isNew.value ? form.runtime : editMeta.value.runtime;
  if (form.bind_scope === 'service' && isEdgeForm.value) {
    const ids = String(form.bind_app_ids || '').split(',').map(s => s.trim()).filter(Boolean);
    if (!ids.length) { feedback.log(t('rules.edge-service-required'), 'warn'); return; }
  }
  if (form.bind_scope === 'tool') {
    const tools = String(form.bind_tools || '').split(',').map(s => s.trim()).filter(Boolean);
    const servers = String(form.bind_mcp_servers || '').split(',').map(s => s.trim()).filter(Boolean);
    if (!tools.length && !servers.length) { feedback.log(t('rules.tool-bind-required'), 'warn'); return; }
  }
  saving.value = true;
  try {
    const body = await resolveBodyForSave();
    if (isDlp.value && body.entity_type === 'custom_regex' && !(body.pattern || '').trim()) {
      feedback.log(t('rules.custom-regex-required'), 'warn'); saving.value = false; return;
    }
    if (runtime === 'lua' || runtime === 'groovy') {
      const vr = await admin<any>('/rules/validate-script', { method: 'POST', body: JSON.stringify({ layer, runtime, body }) });
      validateOk.value = !!vr.valid;
      validateMsg.value = vr.valid ? t('rules.valid-pass') : t('rules.valid-fail', [(vr.errors || []).join('; ')]);
      if (!vr.valid) { feedback.log(validateMsg.value, 'err'); saving.value = false; return; }
    }
    const isAsync = !!form.is_async;
    const payload = {
      rule_id: ruleId,
      bundle_id: session.bundleId,
      layer, runtime,
      reason_code: form.reason,
      risk_score: isDlp.value ? 0 : Number(form.risk),
      intent_action: isAsync ? 'allow' : (isDlp.value ? 'allow' : form.intent),
      scope: buildScope(),
      body,
      editor_mode: isPrompt.value ? null : (form.editor_mode === 'simple' ? 'simple' : 'advanced'),
      condition: (isPrompt.value || isEdgeForm.value || form.editor_mode !== 'simple') ? null : readConditionPayload(),
      is_async: isAsync,
      async_action_config: buildAsyncCfg()
    };
    try {
      await admin('/rules', { method: 'POST', body: JSON.stringify(payload) });
      feedback.log(isNew.value ? t('rules.created') : t('rules.saved'), 'ok');
      previousBody.value = form.body;
      isNew.value = false;
      await selectRule(ruleId);
      await loadRules();
    } catch (e: any) {
      feedback.log(t('rules.save-fail', [e.message]), 'err');
    }
  } catch (e: any) {
    feedback.log(e.message, 'err');
  } finally {
    saving.value = false;
  }
}

async function activate() {
  if (!selectedRuleId.value) return;
  try { await admin('/rules/' + encodeURIComponent(selectedRuleId.value) + '/rollout/publish', { method: 'POST' }); feedback.log(t('rules.btn-activate'), 'ok'); await selectRule(selectedRuleId.value); await loadRules(); }
  catch (e: any) { feedback.log(e.message, 'err'); }
}
async function disable() {
  if (!selectedRuleId.value) return;
  try { await admin('/rules/' + encodeURIComponent(selectedRuleId.value) + '/rollout/disable', { method: 'POST' }); feedback.log(t('rules.btn-disable'), 'ok'); await selectRule(selectedRuleId.value); await loadRules(); }
  catch (e: any) { feedback.log(e.message, 'err'); }
}
async function recover() {
  if (!selectedRuleId.value) return;
  try { await admin('/rules/' + encodeURIComponent(selectedRuleId.value) + '/rollout/recover', { method: 'POST' }); feedback.log(t('rules.btn-enable'), 'ok'); await selectRule(selectedRuleId.value); await loadRules(); }
  catch (e: any) { feedback.log(e.message, 'err'); }
}

onMounted(async () => {
  await Promise.all([loadListsAndCums(), loadAppIds(), loadTools(), loadMcpServers()]);
  await loadRules();
});
onUnmounted(() => window.removeEventListener('keydown', onEsc));
watch(() => rules.currentLayer, () => { rules.resetDirty(); editorVisible.value = false; loadRules(); });
watch(() => session.tenant, async () => {
  editorVisible.value = false;
  await Promise.all([loadListsAndCums(), loadAppIds(), loadTools(), loadMcpServers()]);
  await loadRules();
});
watch([filterQ, filterState], () => { page.value = 1; });
watch([selectedRuleId, editorVisible], () => { nextTick(syncTableHighlight); });
watch(editorVisible, (open) => {
  if (open) {
    window.addEventListener('keydown', onEsc);
    nextTick(() => scriptEditorRef.value?.refresh?.());
  } else {
    window.removeEventListener('keydown', onEsc);
  }
});
</script>

<style scoped>
.rules-mask {
  position: fixed;
  inset: 0;
  z-index: 3000;
  background: rgba(15, 23, 42, 0.35);
}
.rules-panel {
  position: absolute;
  top: 0;
  right: 0;
  width: min(760px, 100%);
  height: 100%;
  background: #fff;
  box-shadow: -8px 0 24px rgba(15, 23, 42, 0.16);
  display: flex;
  flex-direction: column;
}
.rules-panel-head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  padding: 14px 16px 12px;
  border-bottom: 1px solid var(--v-border);
}
.rules-panel-head h2 {
  margin: 0;
  font-size: 15px;
  font-weight: 600;
  color: #0f172a;
}
.rules-panel-close {
  border: none;
  background: transparent;
  color: #64748b;
  cursor: pointer;
  font-size: 13px;
  padding: 4px 6px;
}
.rules-panel-close:hover { color: #0f172a; background: #f1f5f9; }
.rules-panel-close:focus-visible { outline: 2px solid var(--v-primary); outline-offset: 2px; }
.rules-field { display: inline-flex; align-items: center; gap: 6px; }
.rules-field-label { font-size: 13px; color: #475569; white-space: nowrap; }
.rules-form .rules-section + .rules-section { margin-top: 18px; padding-top: 16px; border-top: 1px solid var(--v-border); }
.rules-section-title { margin: 0 0 12px; font-size: 12px; font-weight: 600; letter-spacing: 0.04em; text-transform: none; color: var(--v-muted); }
.rules-grid { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 12px 16px; }
.rules-form .rules-field { display: flex; flex-direction: column; align-items: stretch; gap: 4px; min-width: 0; }
.rules-form .rules-field-label { white-space: normal; }
.rules-form .rules-field :deep(.el-input),
.rules-form .rules-field :deep(.el-select),
.rules-form .rules-field :deep(.el-input-number) { width: 100%; }
.rules-field-check { justify-content: flex-end; }
.rules-control-row { display: flex; align-items: center; gap: 8px; }
.rules-control-row :deep(.el-select) { flex: 1; min-width: 0; }
.rules-title-row { display: flex; align-items: center; gap: 8px; margin-bottom: 12px; }
.rules-title-row .v-card-title { margin: 0; }
.rules-help {
  width: 22px; height: 22px; flex-shrink: 0; border-radius: 50%;
  border: 1px solid var(--v-border); background: #f8fafc; color: var(--v-muted);
  cursor: pointer; font-size: 12px; line-height: 1; padding: 0;
}
.rules-help:hover, .rules-help:focus-visible { color: var(--v-primary); border-color: var(--v-primary); outline: none; }
.rules-form .v-hint { margin-top: 10px; }
.rules-panel-body {
  flex: 1;
  overflow-y: auto;
  padding: 16px 20px 24px;
}
@media (max-width: 640px) {
  .rules-grid { grid-template-columns: 1fr; }
}
@media (prefers-reduced-motion: reduce) {
  .rules-slide-enter-active,
  .rules-slide-leave-active,
  .rules-slide-enter-active .rules-panel,
  .rules-slide-leave-active .rules-panel { transition: none; }
}
.rules-panel-foot {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
  justify-content: flex-end;
  border-top: 1px solid var(--v-border);
  padding: 10px 16px;
}
.rules-slide-enter-active,
.rules-slide-leave-active { transition: opacity 0.2s ease; }
.rules-slide-enter-active .rules-panel,
.rules-slide-leave-active .rules-panel { transition: transform 0.25s cubic-bezier(0.22, 1, 0.36, 1); }
.rules-slide-enter-from,
.rules-slide-leave-to { opacity: 0; }
.rules-slide-enter-from .rules-panel,
.rules-slide-leave-to .rules-panel { transform: translateX(100%); }
</style>
<style>
.rules-select-popper { z-index: 4100 !important; }
.rules-help-popper { max-width: 420px; line-height: 1.55; }
.rules-help-popper p { margin: 0; }
.rules-help-popper p + p { margin-top: 8px; }
</style>
