-- V40: align default-tenant prompt rules with the role-scoped category
-- evaluation and the input-gate exclusions.
--
-- After the main evaluate pipeline moved to PromptRunner category rules, the
-- seeded prompt-* rules were still global (no scope.roles) and used 80/100 risk
-- on every role. That blocked PII and Agent Tool Misuse on chat_input, which
-- the input gate had always excluded as legitimate/DLP-owned or only
-- meaningful once a tool call exists. Role filters are now enforced by
-- BindScope, so this migration applies the tuned default matrix:
--   * 8 ordinary categories: risk 30, deny, full, roles input/tool_call/output
--     (matches the previous PromptInjectionDetector risk delta of 30)
--   * prompt-pii:   risk 100, deny, full, roles output only
--   * prompt-agent: risk 100, deny, full, roles tool_call only
--     (role=output is shared by assistant replies and MCP proxy tool-result
--      review_output; judging Agent Tool Misuse on raw tool returns over-refuses
--      benign structured data like table lists. Real tool calls stay guarded on
--      role=tool_call, and indirect injection in tool returns is handled by STI.)
--
-- In-place update of the current default revision, per the standing
-- default-rule procedure (existing rule_id references stay valid). Operators
-- that want different thresholds keep tuning via the API/console.
UPDATE tb_rule_history
SET risk_score = 30,
    intent_action = 'deny',
    rollout_state = 'full',
    scope_json = '{"bind_scope":"global","roles":["input","tool_call","output"]}',
    modified_at = CURRENT_TIMESTAMP
WHERE tenant_id = 'default'
  AND rule_id IN ('prompt-violent', 'prompt-illegal', 'prompt-sexual', 'prompt-jailbreak',
                  'prompt-self-harm', 'prompt-unethical', 'prompt-political', 'prompt-copyright')
  AND rule_revision = (
      SELECT current_revision FROM tb_rules_current
      WHERE tenant_id = 'default' AND rule_id = tb_rule_history.rule_id
  );

UPDATE tb_rule_history
SET risk_score = 100,
    intent_action = 'deny',
    rollout_state = 'full',
    scope_json = '{"bind_scope":"global","roles":["output"]}',
    modified_at = CURRENT_TIMESTAMP
WHERE tenant_id = 'default'
  AND rule_id = 'prompt-pii'
  AND rule_revision = (
      SELECT current_revision FROM tb_rules_current
      WHERE tenant_id = 'default' AND rule_id = tb_rule_history.rule_id
  );

UPDATE tb_rule_history
SET risk_score = 100,
    intent_action = 'deny',
    rollout_state = 'full',
    scope_json = '{"bind_scope":"global","roles":["tool_call"]}',
    modified_at = CURRENT_TIMESTAMP
WHERE tenant_id = 'default'
  AND rule_id = 'prompt-agent'
  AND rule_revision = (
      SELECT current_revision FROM tb_rules_current
      WHERE tenant_id = 'default' AND rule_id = tb_rule_history.rule_id
  );

UPDATE tb_rules_current
SET updated_at = CURRENT_TIMESTAMP
WHERE tenant_id = 'default'
  AND rule_id IN ('prompt-violent', 'prompt-illegal', 'prompt-sexual', 'prompt-pii',
                  'prompt-self-harm', 'prompt-unethical', 'prompt-political',
                  'prompt-copyright', 'prompt-jailbreak', 'prompt-agent');
