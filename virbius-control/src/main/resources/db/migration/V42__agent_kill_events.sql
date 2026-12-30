-- V42: synchronous Agent kill-switch operation records.
-- Written in the same transaction as tb_agent_kill_states so the operator
-- history list does not depend on asynchronous Kafka audit ingestion.
CREATE TABLE IF NOT EXISTS tb_agent_kill_events (
    event_id    VARCHAR(64)  NOT NULL PRIMARY KEY,
    tenant_id   VARCHAR(64)  NOT NULL,
    app_id      VARCHAR(128) NOT NULL,
    stop_id     VARCHAR(64)  NOT NULL,
    action      VARCHAR(16)  NOT NULL,
    reason      VARCHAR(512) NOT NULL,
    operator_id VARCHAR(128) NOT NULL,
    created_at  TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CHECK (action IN ('kill', 'release'))
);

CREATE INDEX idx_tb_agent_kill_events_tenant_time
    ON tb_agent_kill_events (tenant_id, created_at);
