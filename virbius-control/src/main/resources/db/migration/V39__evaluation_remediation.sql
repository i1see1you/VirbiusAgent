-- V39: current state of evaluation one-click remediation (create_rule only in MVP).
CREATE TABLE IF NOT EXISTS tb_evaluation_remediation (
    remediation_id  VARCHAR(64)  NOT NULL PRIMARY KEY,
    tenant_id       VARCHAR(64)  NOT NULL,
    report_id       VARCHAR(64)  NOT NULL,
    risk_id         VARCHAR(64)  NOT NULL,
    check_id        VARCHAR(128) NOT NULL,
    plan_id         VARCHAR(128) NOT NULL,
    action_type     VARCHAR(32)  NOT NULL,
    app_id          VARCHAR(128) NOT NULL,
    app_id_source   VARCHAR(32)  NOT NULL,
    target_id       VARCHAR(128),
    apply_status    VARCHAR(32)  NOT NULL,
    rollout_state   VARCHAR(32),
    dispatch_status VARCHAR(32)  NOT NULL,
    payload_hash    VARCHAR(64),
    error           TEXT,
    requested_by    VARCHAR(128),
    created_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE (tenant_id, report_id, risk_id, plan_id, app_id)
);
