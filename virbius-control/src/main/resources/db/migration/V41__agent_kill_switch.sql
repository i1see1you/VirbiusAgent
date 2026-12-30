-- V41: agent kill switch (MVP: block new calls for a tenant+app_id).
-- One current state row per logical Agent; history lives in the audit chain.
CREATE TABLE IF NOT EXISTS tb_agent_kill_states (
    tenant_id   VARCHAR(64)  NOT NULL,
    app_id      VARCHAR(128) NOT NULL,
    status      VARCHAR(16)  NOT NULL,
    version     BIGINT       NOT NULL DEFAULT 0,
    stop_id     VARCHAR(64)  NOT NULL,
    reason      VARCHAR(512) NOT NULL,
    operator_id VARCHAR(128) NOT NULL,
    updated_at  TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (tenant_id, app_id),
    CHECK (status IN ('active', 'released'))
);

CREATE INDEX idx_tb_agent_kill_states_status
    ON tb_agent_kill_states (tenant_id, status, updated_at);
