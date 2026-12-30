-- virbius-control 表结构（PostgreSQL / MySQL / SQLite 通用 JDBC 方言）
-- 时间列用 TIMESTAMP；主键/短文本用 VARCHAR；JSON 用 TEXT

CREATE TABLE IF NOT EXISTS tb_tenants (
    tenant_id   VARCHAR(64) PRIMARY KEY,
    name        VARCHAR(255) NOT NULL,
    created_at  TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS tb_bundles (
    tenant_id         VARCHAR(64) NOT NULL,
    bundle_id         VARCHAR(128) NOT NULL,
    version           VARCHAR(64) NOT NULL,
    status            VARCHAR(32) NOT NULL DEFAULT 'draft',
    publish_id        VARCHAR(64),
    sync_ack_json     TEXT,
    metadata_json     TEXT,
    metadata_version  INTEGER NOT NULL DEFAULT 0,
    created_at        TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at        TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (tenant_id, bundle_id, version)
);

CREATE TABLE IF NOT EXISTS tb_rules_current (
    tenant_id         VARCHAR(64) NOT NULL,
    rule_id           VARCHAR(128) NOT NULL,
    current_revision  INTEGER NOT NULL,
    bundle_id         VARCHAR(128) NOT NULL,
    layer             VARCHAR(32) NOT NULL,
    runtime           VARCHAR(32) NOT NULL,
    reason_code       VARCHAR(64) NOT NULL,
    intent_action     VARCHAR(32) NOT NULL DEFAULT 'deny',
    rollout_state     VARCHAR(16) NOT NULL DEFAULT 'draft',
    updated_at        TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (tenant_id, rule_id)
);

CREATE TABLE IF NOT EXISTS tb_rule_history (
    tenant_id       VARCHAR(64) NOT NULL,
    rule_id         VARCHAR(128) NOT NULL,
    rule_revision   INTEGER NOT NULL,
    bundle_id       VARCHAR(128) NOT NULL,
    layer           VARCHAR(32) NOT NULL,
    runtime         VARCHAR(32) NOT NULL,
    reason_code     VARCHAR(64) NOT NULL,
    risk_score      INTEGER NOT NULL DEFAULT 100,
    scope_json      TEXT,
    body_json       TEXT,
    body_hash       VARCHAR(64),
    intent_action   VARCHAR(32) NOT NULL DEFAULT 'deny',
    is_async        INTEGER NOT NULL DEFAULT 0,
    async_action_config TEXT,
    rollout_state   VARCHAR(16) NOT NULL DEFAULT 'draft',
    canary_percent  INTEGER,
effective_from  TIMESTAMP NOT NULL,
effective_to    TIMESTAMP,
modified_at     TIMESTAMP NOT NULL,
modified_by     VARCHAR(64),
publish_id      VARCHAR(64),
    PRIMARY KEY (tenant_id, rule_id, rule_revision),
    CHECK (risk_score >= 0 AND risk_score <= 100),
    CHECK (rollout_state IN ('draft', 'disabled', 'dry_run', 'canary', 'full')),
    CHECK (
        (rollout_state = 'canary' AND canary_percent BETWEEN 1 AND 100)
        OR (rollout_state <> 'canary' AND canary_percent IS NULL)
    )
);

CREATE INDEX IF NOT EXISTS idx_tb_rule_history_tenant_layer
    ON tb_rule_history (tenant_id, layer);

CREATE INDEX IF NOT EXISTS idx_tb_rule_history_effective
    ON tb_rule_history (tenant_id, rule_id, effective_to);

-- risk_score：0=放行，1–99=灰区，100=应拦截
-- 旧库请 VIRBIUS_REBUILD_DB=1 重建

-- Named access lists (list_name model; allow/deny via list_match rule risk_score)
CREATE TABLE IF NOT EXISTS tb_access_list_meta (
    tenant_id    VARCHAR(64) NOT NULL,
    list_name    VARCHAR(128) NOT NULL,
    dimension    VARCHAR(32) NOT NULL,
    remark       VARCHAR(512),
    created_at   TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at   TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (tenant_id, list_name)
);

CREATE TABLE IF NOT EXISTS tb_access_list_entry (
    tenant_id    VARCHAR(64) NOT NULL,
    list_name    VARCHAR(128) NOT NULL,
    `value`      VARCHAR(512) NOT NULL,
    remark       VARCHAR(512),
    expires_at   TIMESTAMP,
    created_at   TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (tenant_id, list_name, `value`)
);

CREATE INDEX IF NOT EXISTS idx_tb_access_list_entry_tenant
    ON tb_access_list_entry (tenant_id, list_name);

-- Cumulative counter definitions (window + dimension only; conditions on rules)
CREATE TABLE IF NOT EXISTS tb_cumulative (
    tenant_id              VARCHAR(64) NOT NULL,
    cumulative_name        VARCHAR(128) NOT NULL,
    description            VARCHAR(512),
    dimension              VARCHAR(32) NOT NULL,
    window_kind            VARCHAR(32) NOT NULL,
    window_minutes         INTEGER,
    window_hours           INTEGER,
    timezone               VARCHAR(64),
    priority               INTEGER NOT NULL DEFAULT 0,
    status                 VARCHAR(16) NOT NULL DEFAULT 'active',
    ingest_predicate_runtime VARCHAR(16),
    ingest_predicate       TEXT,
    created_at             TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at             TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (tenant_id, cumulative_name),
    CHECK (window_kind IN ('rolling', 'calendar_day')),
    CHECK (status IN ('active', 'disabled'))
);

CREATE TABLE IF NOT EXISTS tb_tenant_rollout_policy (
    tenant_id                   VARCHAR(64) PRIMARY KEY,
    auto_mode                   VARCHAR(16) NOT NULL DEFAULT 'assisted',
    canary_ladder_json          TEXT NOT NULL DEFAULT '[5,20,50,100]',
    min_dry_run_hours           INTEGER NOT NULL DEFAULT 1,
    min_review_count            INTEGER NOT NULL DEFAULT 100,
    max_review_rate             REAL NOT NULL DEFAULT 0.05,
    max_review_spike_ratio      REAL NOT NULL DEFAULT 2.0,
    min_hours_per_step          INTEGER NOT NULL DEFAULT 12,
    min_block_samples_per_step  INTEGER NOT NULL DEFAULT 10,
    allow_force                 INTEGER NOT NULL DEFAULT 1,
    rollback_block_spike_ratio  REAL NOT NULL DEFAULT 3.0,
    edge_audit_sample_rate_allow REAL NOT NULL DEFAULT 0.1,
    max_concurrent_rollouts     INTEGER NOT NULL DEFAULT 20,
    updated_at                  TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS tb_rule_ladder_state (
    tenant_id          VARCHAR(64) NOT NULL,
    rule_id            VARCHAR(128) NOT NULL,
    ladder_status      VARCHAR(16) NOT NULL DEFAULT 'idle',
    ladder_started_at  TIMESTAMP,
    updated_at         TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (tenant_id, rule_id)
);

CREATE TABLE IF NOT EXISTS tb_rule_rollout_event (
    id               INTEGER PRIMARY KEY,
    tenant_id        VARCHAR(64) NOT NULL,
    rule_id          VARCHAR(128) NOT NULL,
    rule_revision    INTEGER NOT NULL,
    rollout_state    VARCHAR(16) NOT NULL,
    canary_percent   INTEGER,
    `trigger`          VARCHAR(32) NOT NULL,
    operator         VARCHAR(64),
    effective_at     TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS tb_rule_gate_log (
    id                    INTEGER PRIMARY KEY,
    tenant_id             VARCHAR(64) NOT NULL,
    rule_id               VARCHAR(128) NOT NULL,
    from_state            VARCHAR(16),
    to_state              VARCHAR(16),
    pass                  INTEGER NOT NULL,
    reasons_json          TEXT,
    metrics_snapshot_json TEXT,
    operator              VARCHAR(64),
    comment               TEXT,
    created_at            TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS tb_audit_events (
    id                INTEGER PRIMARY KEY,
    event_id          VARCHAR(128),
    trace_id          VARCHAR(128) NOT NULL,
    trace_id_source   VARCHAR(16),
    tenant_id         VARCHAR(64) NOT NULL,
    scene             VARCHAR(64) NOT NULL,
    layer             VARCHAR(16) NOT NULL,
    tool_name         VARCHAR(128),
    rule_id           VARCHAR(128) NOT NULL,
    rule_revision     INTEGER NOT NULL,
    reason_code       VARCHAR(64) NOT NULL,
    effective_action  VARCHAR(16) NOT NULL,
    max_risk_score    INTEGER NOT NULL,
    rollout_state     VARCHAR(16),
    canary_percent    INTEGER,
    in_canary_bucket  INTEGER,
    degraded          INTEGER,
    sampled_allow     INTEGER,
    sample_rate_allow REAL,
    intercepted_at    TIMESTAMP NOT NULL,
    user_id           VARCHAR(256),
    device_id         VARCHAR(256),
    session_id        VARCHAR(128),
    agent_aid         VARCHAR(256),
    app_id            VARCHAR(128),
    subject_source    VARCHAR(16),
    token_iss         VARCHAR(64),
    audit_seq         BIGINT      NOT NULL DEFAULT 0,
    prev_hash         VARCHAR(128) NOT NULL DEFAULT '',
    curr_hash         VARCHAR(128) NOT NULL DEFAULT '',
    created_at        TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE INDEX IF NOT EXISTS idx_tb_audit_events_rule ON tb_audit_events (tenant_id, rule_id, intercepted_at);

-- NOTE: idx_audit_events_tenant_session is created by SqliteSchemaEvolver at
-- startup (after the session_id column is ensured on existing databases);
-- spring.sql.init runs before the evolver, so the index cannot live here.
-- MySQL/prod gets it from V20__audit_event_session_id.sql via Flyway.

CREATE UNIQUE INDEX IF NOT EXISTS uq_tb_audit_events_event_id ON tb_audit_events (event_id);

CREATE INDEX IF NOT EXISTS idx_audit_tenant_rule_time
  ON tb_audit_events(tenant_id, rule_id, intercepted_at);

CREATE INDEX IF NOT EXISTS idx_audit_events_tenant_seq ON tb_audit_events (tenant_id, audit_seq);

CREATE TABLE IF NOT EXISTS tb_audit_ingest_checkpoint (
    stream_key      VARCHAR(128) PRIMARY KEY,
    last_entry_id   VARCHAR(64) NOT NULL,
    updated_at      TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE INDEX IF NOT EXISTS idx_audit_tenant_rule_time
  ON tb_audit_events(tenant_id, rule_id, intercepted_at);

CREATE TABLE IF NOT EXISTS tb_rule_metrics_1m (
    tenant_id           VARCHAR(64) NOT NULL,
    rule_id             VARCHAR(128) NOT NULL,
    minute_bucket       TIMESTAMP NOT NULL,
    rollout_state       VARCHAR(16),
    canary_percent      INTEGER,
    cnt_review          INTEGER NOT NULL DEFAULT 0,
    cnt_block           INTEGER NOT NULL DEFAULT 0,
    cnt_challenge         INTEGER NOT NULL DEFAULT 0,
    cnt_allow           INTEGER NOT NULL DEFAULT 0,
    cnt_total_requests  INTEGER NOT NULL DEFAULT 0,
    cnt_degraded        INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (tenant_id, rule_id, minute_bucket)
);

CREATE TABLE IF NOT EXISTS tb_tenant_request_stats_1h (
    tenant_id    VARCHAR(64) NOT NULL,
    scene        VARCHAR(64) NOT NULL,
    layer        VARCHAR(16) NOT NULL,
    hour_bucket  TIMESTAMP NOT NULL,
    cnt_total    INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (tenant_id, scene, layer, hour_bucket)
);

CREATE TABLE IF NOT EXISTS tb_edge_artifact_meta (
    tenant_id         VARCHAR(64) NOT NULL,
    app_id            VARCHAR(128) NOT NULL,
    pool              VARCHAR(16) NOT NULL DEFAULT 'stable',
    artifact_revision BIGINT NOT NULL DEFAULT 0,
    content_sha256    VARCHAR(64) NOT NULL,
    published_at      TIMESTAMP NOT NULL,
    PRIMARY KEY (tenant_id, app_id, pool)
);

CREATE TABLE IF NOT EXISTS tb_tenant_api_credential (
    credential_id   VARCHAR(36)  NOT NULL,
    tenant_id       VARCHAR(64)  NOT NULL,
    `role`          VARCHAR(32)  NOT NULL,
    key_hash        VARCHAR(64)  NOT NULL,
    key_prefix      VARCHAR(16)  NOT NULL,
    label           VARCHAR(128),
    status          VARCHAR(16)  NOT NULL DEFAULT 'active',
    created_by      VARCHAR(64),
    created_at      TIMESTAMP    NOT NULL,
    revoked_at      TIMESTAMP,
    last_used_at    TIMESTAMP,
    hash_algo       VARCHAR(24)  NOT NULL DEFAULT 'legacy-sha256',
    PRIMARY KEY (credential_id),
    UNIQUE (key_hash),
    CHECK (`role` IN ('tenant_viewer', 'tenant_admin', 'platform_admin')),
    CHECK (status IN ('active', 'revoked'))
);

CREATE INDEX IF NOT EXISTS idx_tb_tenant_api_cred_tenant
    ON tb_tenant_api_credential (tenant_id, status);

CREATE TABLE IF NOT EXISTS tb_deploy_state (
    tenant_id   VARCHAR(64) NOT NULL,
    layer       VARCHAR(16) NOT NULL,
    deployed_at TIMESTAMP NOT NULL,
    artifact    TEXT,
    PRIMARY KEY (tenant_id, layer),
    CHECK (layer IN ('gateway', 'cloud', 'edge'))
);

CREATE TABLE IF NOT EXISTS tb_bundle_releases (
    tenant_id        VARCHAR(64) NOT NULL,
    bundle_id        VARCHAR(128) NOT NULL,
    version          VARCHAR(64) NOT NULL,
    status           VARCHAR(32) NOT NULL DEFAULT 'deploying',
    frozen_snapshot  TEXT NOT NULL,
    created_at       TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    deployed_at      TIMESTAMP,
    PRIMARY KEY (tenant_id, bundle_id, version),
    CHECK (status IN ('deploying', 'active', 'superseded', 'failed'))
);

CREATE TABLE IF NOT EXISTS tb_bundle_active (
    tenant_id        VARCHAR(64) NOT NULL,
    bundle_id        VARCHAR(128) NOT NULL,
    release_version  VARCHAR(64) NOT NULL,
    updated_at       TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (tenant_id, bundle_id)
);

CREATE TABLE IF NOT EXISTS tb_bundle_staging (
    tenant_id        VARCHAR(64) NOT NULL,
    bundle_id        VARCHAR(128) NOT NULL,
    layer            VARCHAR(16) NOT NULL,
    base_version     VARCHAR(64) NOT NULL,
    status           VARCHAR(16) NOT NULL DEFAULT 'editing',
    rule_diffs       TEXT NOT NULL DEFAULT '{}',
    version          INTEGER NOT NULL DEFAULT 1,
    updated_at       TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (tenant_id, bundle_id, layer),
    CHECK (layer IN ('edge', 'gateway', 'cloud', 'falco', 'sandbox')),
    CHECK (status IN ('editing', 'deploying', 'deployed'))
);

CREATE TABLE IF NOT EXISTS tb_gateway_artifact_meta (
    tenant_id              VARCHAR(64) PRIMARY KEY,
    artifact_revision      BIGINT       NOT NULL DEFAULT 0,
    access_lists_sha256    VARCHAR(64)  NOT NULL,
    published_at           TIMESTAMP    NOT NULL,
    publish_id             VARCHAR(36),
    `trigger`              VARCHAR(32),
    storage                VARCHAR(16)  NOT NULL DEFAULT 'redis'
);

-- Deploy rollout: machine-bucket canary deployment of a bundle release across cloud + gateway.
CREATE TABLE IF NOT EXISTS tb_deploy_rollout (
    deploy_id              VARCHAR(64)  PRIMARY KEY,
    tenant_id              VARCHAR(64)  NOT NULL,
    bundle_id              VARCHAR(128) NOT NULL DEFAULT 'demo-default',
    state                  VARCHAR(16)  NOT NULL,
    canary_percent         INTEGER      NOT NULL DEFAULT 0,
    edge_deployed          INTEGER      NOT NULL DEFAULT 0,
    target_version         VARCHAR(64)  NOT NULL,
    prev_version           VARCHAR(64),
    canary_engine_revision  BIGINT,
    stable_engine_revision  BIGINT,
    canary_gateway_revision BIGINT,
    stable_gateway_revision BIGINT,
    canary_edge_revision   BIGINT,
    stable_edge_revision   BIGINT,
    canary_falco_revision  BIGINT,
    stable_falco_revision  BIGINT,
    canary_ladder          TEXT         NOT NULL DEFAULT '[5,20,50,100]',
    started_at             TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at             TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    finalized_at           TIMESTAMP,
    operator               VARCHAR(64),
    note                   TEXT,
    CHECK (state IN ('pending','canary','paused','full','edge_done','rolled_back','finalized'))
);

CREATE INDEX IF NOT EXISTS idx_tb_deploy_rollout_tenant
    ON tb_deploy_rollout (tenant_id, started_at DESC);

CREATE INDEX IF NOT EXISTS idx_tb_deploy_rollout_active
    ON tb_deploy_rollout (tenant_id, state);

-- Deploy event audit log (state transitions, rule demotions, gate evaluations).
CREATE TABLE IF NOT EXISTS tb_deploy_event (
    event_id     VARCHAR(64)  PRIMARY KEY,
    deploy_id    VARCHAR(64)  NOT NULL,
    tenant_id    VARCHAR(64)  NOT NULL,
    event_type   VARCHAR(32)  NOT NULL,
    reason       VARCHAR(64),
    rule_id      VARCHAR(128),
    from_state   VARCHAR(16),
    from_percent INTEGER,
    to_state     VARCHAR(16),
    to_percent   INTEGER,
    layer        VARCHAR(32),
    operator     VARCHAR(64),
    note         TEXT,
    created_at   TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE INDEX IF NOT EXISTS idx_tb_deploy_event_deploy
    ON tb_deploy_event (deploy_id, created_at);

CREATE INDEX IF NOT EXISTS idx_tb_deploy_event_rule
    ON tb_deploy_event (tenant_id, rule_id);

-- Agent decision chain trace (input → reasoning → tool_call → tool_result → output)
CREATE TABLE IF NOT EXISTS tb_agent_trace (
    id               INTEGER      PRIMARY KEY AUTOINCREMENT,
    trace_id         VARCHAR(128) NOT NULL,
    session_id       VARCHAR(128) NOT NULL,
    tenant_id        VARCHAR(64)  NOT NULL,
    step_id          VARCHAR(64)  NOT NULL,
    parent_step_id   VARCHAR(64),
    step_seq         INTEGER      NOT NULL DEFAULT 0,
    step_type        VARCHAR(32)  NOT NULL,
    layer            VARCHAR(16)  NOT NULL DEFAULT 'edge',
    user_id          VARCHAR(256),
    device_id        VARCHAR(256),
    input_role       VARCHAR(16),
    input_content_hash VARCHAR(64),
    tool_name        VARCHAR(128),
    tool_args_hash   VARCHAR(128),
    tool_args        TEXT,
    tool_decision    VARCHAR(16),
    rule_id          VARCHAR(128),
    reason_code      VARCHAR(64),
    risk_score       INTEGER      DEFAULT 0,
    tool_status      VARCHAR(16),
    tool_duration_ms INTEGER,
    tool_result_preview TEXT,
    chain_seq        INTEGER      NOT NULL DEFAULT 0,
    prev_hash        VARCHAR(128) NOT NULL DEFAULT '',
    curr_hash        VARCHAR(128) NOT NULL DEFAULT '',
    content_ref      VARCHAR(256),
    content_size     INTEGER,
    content_sampled  INTEGER      DEFAULT 0,
    dlp_masked       INTEGER      DEFAULT 0,
    upstream_name    VARCHAR(128),
    app_id           VARCHAR(128),
    occurred_at      TIMESTAMP    NOT NULL,
    created_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE (trace_id, step_id)
);

CREATE INDEX IF NOT EXISTS idx_agent_trace_session
    ON tb_agent_trace (tenant_id, session_id, step_seq);
CREATE INDEX IF NOT EXISTS idx_agent_trace_trace
    ON tb_agent_trace (tenant_id, trace_id, occurred_at);
CREATE INDEX IF NOT EXISTS idx_agent_trace_tool
    ON tb_agent_trace (tenant_id, tool_name, occurred_at);
CREATE INDEX IF NOT EXISTS idx_agent_trace_type
    ON tb_agent_trace (tenant_id, step_type, occurred_at);

CREATE TABLE IF NOT EXISTS tb_trace_ingest_checkpoint (
    stream_key      VARCHAR(128) PRIMARY KEY,
    last_entry_id   VARCHAR(64)  NOT NULL,
    updated_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP
);

-- ============================================================
-- Tool Registry (§14.1) — canonical tool metadata
-- Replaces ad-hoc tool config extraction from bind_scope=tool rules.
-- ============================================================
CREATE TABLE IF NOT EXISTS tb_tool_registry (
    tenant_id            VARCHAR(64)  NOT NULL,
    tool_name            VARCHAR(128) NOT NULL,
    risk_class           VARCHAR(16)  NOT NULL DEFAULT 'low',
    sandbox_type         VARCHAR(16)  NOT NULL DEFAULT 'none',
    timeout_ms           INTEGER      NOT NULL DEFAULT 30000,
    fast_path            INTEGER      NOT NULL DEFAULT 0,
    allowed_args_schema  TEXT,
    description          VARCHAR(255),
    approval_mode        VARCHAR(8)   NOT NULL DEFAULT 'strict',
    arg_transforms       TEXT,
    created_at           TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at           TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (tenant_id, tool_name),
    CHECK (risk_class IN ('low', 'medium', 'high', 'network')),
    CHECK (sandbox_type IN ('none', 'landlock', 'gvisor')),
    CHECK (timeout_ms >= 1000 AND timeout_ms <= 300000),
    CHECK (approval_mode IN ('strict', 'lax'))
);

CREATE INDEX IF NOT EXISTS idx_tb_tool_registry_tenant
    ON tb_tool_registry (tenant_id);

-- ============================================================
-- License (Agent identity management, Ed25519-signed JWT)
-- ============================================================

CREATE TABLE IF NOT EXISTS tb_agent_licenses (
    license_id      VARCHAR(64)  NOT NULL,
    tenant_id       VARCHAR(64)  NOT NULL,
    app_id          VARCHAR(128) NOT NULL,
    allowed_tools   TEXT         NOT NULL DEFAULT '[]',
    risk_quota      INTEGER      NOT NULL DEFAULT 60,
    tool_rate_limit INTEGER      NOT NULL DEFAULT 50,
    expiry          TIMESTAMP    NOT NULL,
    issued_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    status          VARCHAR(16)  NOT NULL DEFAULT 'active',
    signature_hash   VARCHAR(64)  NOT NULL,
    agent_name      VARCHAR(256) NOT NULL DEFAULT '',
    description     TEXT         NOT NULL DEFAULT '',
    agent_aid       VARCHAR(256) NOT NULL DEFAULT '',
    created_by      VARCHAR(64),
    created_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    revoked_at      TIMESTAMP,
    revoke_reason   VARCHAR(255),
    PRIMARY KEY (license_id),
    CHECK (status IN ('active', 'revoked', 'expired')),
    CHECK (risk_quota >= 0 AND risk_quota <= 100)
);

CREATE INDEX IF NOT EXISTS idx_tb_agent_licenses_tenant_app
    ON tb_agent_licenses (tenant_id, app_id, status);

CREATE INDEX IF NOT EXISTS idx_tb_agent_licenses_app
    ON tb_agent_licenses (app_id, status);

CREATE INDEX IF NOT EXISTS idx_tb_agent_licenses_aid
    ON tb_agent_licenses (agent_aid);

CREATE TABLE IF NOT EXISTS tb_license_keys (
    key_id          VARCHAR(64)  PRIMARY KEY,
    tenant_id       VARCHAR(64)  NOT NULL,
    public_key_pem  TEXT         NOT NULL,
    private_key_enc TEXT         NOT NULL,
    algorithm       VARCHAR(16)  NOT NULL DEFAULT 'EdDSA',
    status          VARCHAR(16)  NOT NULL DEFAULT 'active',
    created_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    rotated_at      TIMESTAMP,
    CHECK (status IN ('active', 'rotated', 'revoked'))
);

CREATE INDEX IF NOT EXISTS idx_tb_license_keys_tenant
    ON tb_license_keys (tenant_id, status);

CREATE TABLE IF NOT EXISTS tb_license_revocations (
    id              INTEGER      PRIMARY KEY AUTOINCREMENT,
    license_id      VARCHAR(64)  NOT NULL,
    tenant_id       VARCHAR(64)  NOT NULL,
    app_id          VARCHAR(128) NOT NULL,
    revoked_by      VARCHAR(64),
    revoke_reason   VARCHAR(255),
    revoked_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    agent_aid       VARCHAR(256),
    expires_at      TIMESTAMP
);

CREATE INDEX IF NOT EXISTS idx_tb_license_revocations_license
    ON tb_license_revocations (license_id);

-- ============================================================
-- Evaluate-token authentication (P0-min: control single-path issuance)
-- ============================================================

CREATE TABLE IF NOT EXISTS tb_evaluate_token_issuers (
    kid                   VARCHAR(64)  PRIMARY KEY,
    key_type              VARCHAR(16)  NOT NULL DEFAULT 'control',
    public_key_pem        TEXT         NOT NULL,
    encrypted_private_key TEXT         NOT NULL,
    status                VARCHAR(16)  NOT NULL DEFAULT 'active',
    description           VARCHAR(255) NOT NULL DEFAULT '',
    created_at            TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    retired_at            TIMESTAMP,
    active_guard          VARCHAR(64) GENERATED ALWAYS AS (
                             CASE WHEN status = 'active' THEN '__SINGLETON__' ELSE kid END
                         ) STORED,
    CHECK (status IN ('active', 'retired'))
);
-- At most one active issuer, storage-enforced (see V19 for rationale).
CREATE UNIQUE INDEX IF NOT EXISTS uk_evaluate_token_issuers_active
    ON tb_evaluate_token_issuers (active_guard);

CREATE TABLE IF NOT EXISTS tb_evaluate_tokens (
    jti           VARCHAR(64)  PRIMARY KEY,
    subject       VARCHAR(256) NOT NULL,
    tenant_id     VARCHAR(64),
    app_id        VARCHAR(128),
    license_id    VARCHAR(64),
    sid           VARCHAR(128),
    issued_at     TIMESTAMP    NOT NULL,
    expires_at    TIMESTAMP    NOT NULL,
    status        VARCHAR(16)  NOT NULL DEFAULT 'active',
    revoked_at    TIMESTAMP,
    revoke_reason VARCHAR(255),
    CHECK (status IN ('active', 'revoked'))
);

CREATE INDEX IF NOT EXISTS idx_tb_evaluate_tokens_subject
    ON tb_evaluate_tokens (subject, status);

CREATE INDEX IF NOT EXISTS idx_tb_evaluate_tokens_expiry
    ON tb_evaluate_tokens (expires_at);

-- ============================================================
-- Audit hash chain (per-tenant tamper-evident chain)
-- ============================================================

CREATE TABLE IF NOT EXISTS tb_audit_chain_state (
    tenant_id   VARCHAR(64)  PRIMARY KEY,
    seq         BIGINT       NOT NULL DEFAULT 0,
    last_hash   VARCHAR(128) NOT NULL DEFAULT '',
    version     INT          NOT NULL DEFAULT 0,
    updated_at  TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP
);

-- Per-session trace chain state (V14 / A3)
CREATE TABLE IF NOT EXISTS tb_trace_chain_state (
    tenant_id   VARCHAR(64)  NOT NULL,
    session_id  VARCHAR(128) NOT NULL,
    seq         BIGINT       NOT NULL DEFAULT 0,
    last_hash   VARCHAR(128) NOT NULL DEFAULT '',
    version     INT          NOT NULL DEFAULT 0,
    updated_at  TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (tenant_id, session_id)
);

-- Daily Merkle anchor over session chain heads (V14 / A3)
CREATE TABLE IF NOT EXISTS tb_audit_daily_anchor (
    tenant_id   VARCHAR(64)  NOT NULL,
    anchor_date VARCHAR(10)  NOT NULL,
    root_hash   VARCHAR(128) NOT NULL,
    sessions    INTEGER      NOT NULL DEFAULT 0,
    events      INTEGER      NOT NULL DEFAULT 0,
    created_at  TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (tenant_id, anchor_date)
);

-- Retention policy (V14 / A5): mode 'archive' copies to *_archive, keeps originals.
CREATE TABLE IF NOT EXISTS tb_tenant_retention_policy (
    tenant_id      VARCHAR(64) NOT NULL,
    table_name     VARCHAR(64) NOT NULL,
    retention_days INTEGER     NOT NULL DEFAULT 180,
    mode           VARCHAR(8)  NOT NULL DEFAULT 'archive',
    updated_at     TIMESTAMP   NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (tenant_id, table_name)
);

-- Archive mirrors (V14 / A5), same shape as sources + archived_at.
CREATE TABLE IF NOT EXISTS tb_audit_events_archive (
    id                INTEGER PRIMARY KEY,
    event_id          VARCHAR(128),
    trace_id          VARCHAR(128) NOT NULL,
    trace_id_source   VARCHAR(16),
    tenant_id         VARCHAR(64) NOT NULL,
    scene             VARCHAR(64) NOT NULL,
    layer             VARCHAR(16) NOT NULL,
    tool_name         VARCHAR(128),
    rule_id           VARCHAR(128) NOT NULL,
    rule_revision     INTEGER NOT NULL,
    reason_code       VARCHAR(64) NOT NULL,
    effective_action  VARCHAR(16) NOT NULL,
    max_risk_score    INTEGER NOT NULL,
    rollout_state     VARCHAR(16),
    canary_percent    INTEGER,
    in_canary_bucket  INTEGER,
    degraded          INTEGER,
    sampled_allow     INTEGER,
    sample_rate_allow REAL,
    intercepted_at    TIMESTAMP NOT NULL,
    user_id           VARCHAR(256),
    device_id         VARCHAR(256),
    session_id        VARCHAR(128),
    agent_aid         VARCHAR(256),
    app_id            VARCHAR(128),
    subject_source    VARCHAR(16),
    token_iss         VARCHAR(64),
    audit_seq         BIGINT      NOT NULL DEFAULT 0,
    prev_hash         VARCHAR(128) NOT NULL DEFAULT '',
    curr_hash         VARCHAR(128) NOT NULL DEFAULT '',
    created_at        TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    archived_at       TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
);
-- Dev-only parity gap: MySQL gets this via CREATE TABLE ... LIKE tb_audit_events
-- (which copies uq_tb_audit_events_event_id); the explicit SQLite table needs it.
CREATE UNIQUE INDEX IF NOT EXISTS uq_tb_audit_events_archive_event_id ON tb_audit_events_archive (event_id);

CREATE TABLE IF NOT EXISTS tb_agent_trace_archive (
    id               INTEGER      PRIMARY KEY,
    trace_id         VARCHAR(128) NOT NULL,
    session_id       VARCHAR(128) NOT NULL,
    tenant_id        VARCHAR(64)  NOT NULL,
    step_id          VARCHAR(64)  NOT NULL,
    parent_step_id   VARCHAR(64),
    step_seq         INTEGER      NOT NULL DEFAULT 0,
    step_type        VARCHAR(32)  NOT NULL,
    layer            VARCHAR(16)  NOT NULL DEFAULT 'edge',
    user_id          VARCHAR(256),
    device_id        VARCHAR(256),
    input_role       VARCHAR(16),
    input_content_hash VARCHAR(64),
    tool_name        VARCHAR(128),
    tool_args_hash   VARCHAR(128),
    tool_args        TEXT,
    tool_decision    VARCHAR(16),
    rule_id          VARCHAR(128),
    reason_code      VARCHAR(64),
    risk_score       INTEGER      DEFAULT 0,
    tool_status      VARCHAR(16),
    tool_duration_ms INTEGER,
    tool_result_preview TEXT,
    chain_seq        INTEGER      NOT NULL DEFAULT 0,
    prev_hash        VARCHAR(128) NOT NULL DEFAULT '',
    curr_hash        VARCHAR(128) NOT NULL DEFAULT '',
    content_ref      VARCHAR(256),
    content_size     INTEGER,
    content_sampled  INTEGER      DEFAULT 0,
    dlp_masked       INTEGER      DEFAULT 0,
    upstream_name    VARCHAR(128),
    app_id           VARCHAR(128),
    occurred_at      TIMESTAMP    NOT NULL,
    created_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    archived_at      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE (trace_id, step_id)
);

-- Export job ledger (V14 / A7): every export leaves a row here.
CREATE TABLE IF NOT EXISTS tb_audit_export_job (
    job_id       VARCHAR(64)  PRIMARY KEY,
    tenant_id    VARCHAR(64)  NOT NULL,
    requester    VARCHAR(128) NOT NULL,
    filters_json TEXT         NOT NULL,
    status       VARCHAR(16)  NOT NULL DEFAULT 'queued',
    file_path    VARCHAR(512),
    file_sha256  VARCHAR(128),
    file_bytes   BIGINT,
    error        VARCHAR(512),
    created_at   TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    completed_at TIMESTAMP    NULL
);

-- Alerts (V15 / C4)
CREATE TABLE IF NOT EXISTS tb_alert (
    alert_id         VARCHAR(64)  PRIMARY KEY,
    tenant_id        VARCHAR(64)  NOT NULL,
    trace_id         VARCHAR(128),
    session_id       VARCHAR(128),
    scene            VARCHAR(64),
    rule_id          VARCHAR(128),
    reason_code      VARCHAR(64),
    risk_score       INTEGER      NOT NULL DEFAULT 0,
    effective_action VARCHAR(16),
    status           VARCHAR(16)  NOT NULL DEFAULT 'open',   -- open|acked|closed
    created_at       TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    acked_by         VARCHAR(128),
    acked_at         TIMESTAMP    NULL
);
CREATE INDEX IF NOT EXISTS idx_tb_alert_tenant ON tb_alert (tenant_id, status, created_at);

-- Session checkpoints (V15 / C5)
CREATE TABLE IF NOT EXISTS tb_session_checkpoint (
    tenant_id        VARCHAR(64)  NOT NULL,
    session_id       VARCHAR(128) NOT NULL,
    last_chain_seq   BIGINT       NOT NULL DEFAULT 0,
    last_occurred_at TIMESTAMP    NULL,
    event_count      BIGINT       NOT NULL DEFAULT 0,
    tool_names       VARCHAR(512),
    saved_at         TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (tenant_id, session_id)
);

-- ============================================================
-- Challenge approval records (approved / rejected)
-- ============================================================

CREATE TABLE IF NOT EXISTS tb_challenge_approvals (
    id              INTEGER       PRIMARY KEY AUTOINCREMENT,
    challenge_id    VARCHAR(64)  NOT NULL,
    tenant_id       VARCHAR(64)  NOT NULL,
    status          VARCHAR(16)  NOT NULL DEFAULT 'approved',
    tool_name       VARCHAR(256) DEFAULT NULL,
    args_hash       VARCHAR(80)  DEFAULT NULL,
    session_id      VARCHAR(64)  DEFAULT NULL,
    rule_id         VARCHAR(64)  DEFAULT NULL,
    reason_code     VARCHAR(64)  DEFAULT NULL,
    risk_score      INT          DEFAULT 0,
    approval_mode   VARCHAR(8)   DEFAULT NULL,
    created_at      BIGINT       DEFAULT NULL,
    expires_at      BIGINT       DEFAULT NULL,
    approved_by     VARCHAR(64)  DEFAULT NULL,
    approved_at     BIGINT       DEFAULT NULL,
    rejected_by     VARCHAR(64)  DEFAULT NULL,
    rejected_at     BIGINT       DEFAULT NULL,
    comment         TEXT         DEFAULT NULL,
    created_ts      TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE (challenge_id)
);

CREATE INDEX IF NOT EXISTS idx_challenge_approvals_tenant_status
    ON tb_challenge_approvals (tenant_id, status);

-- Per-tenant MCP proxy policy pushed over Redis (hot-reloaded by virbius-mcp-proxy).
CREATE TABLE IF NOT EXISTS tb_proxy_policy (
    tenant_id   VARCHAR(64) PRIMARY KEY,
    body        TEXT        NOT NULL,
    updated_at  TIMESTAMP   NOT NULL DEFAULT CURRENT_TIMESTAMP
);

-- Delegated credential plane (V11 mirror for SQLite/dev).
CREATE TABLE IF NOT EXISTS tb_delegated_credentials (
    tenant_id     VARCHAR(64)  NOT NULL,
    handle        VARCHAR(64)  NOT NULL,
    host          VARCHAR(255) NOT NULL,
    header_name   VARCHAR(64)  NOT NULL,
    header_prefix VARCHAR(32)  NOT NULL DEFAULT '',
    ciphertext    TEXT         NOT NULL,
    status        VARCHAR(16)  NOT NULL DEFAULT 'active',
    created_at    TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at    TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (tenant_id, handle),
    UNIQUE (tenant_id, host)
);

-- Native-tool integration observability (V12 mirror for SQLite/dev, advisory grade).
-- Independent channel; NOT hash-chained; NOT session risk input; best-effort delivery.
CREATE TABLE IF NOT EXISTS tb_tool_observation (
    event_id        VARCHAR(64)  NOT NULL,
    call_id         VARCHAR(64)  NOT NULL,
    phase           VARCHAR(16)  NOT NULL,
    tenant_id       VARCHAR(64)  NOT NULL,
    app_id          VARCHAR(64)  NOT NULL,
    device_id       VARCHAR(128),
    session_id      VARCHAR(128),
    trace_id        VARCHAR(64),
    tool_name       VARCHAR(128),
    duration_ms     INTEGER,
    args_repr       TEXT,
    result_repr     TEXT,
    error           VARCHAR(512),
    source          VARCHAR(32),
    package_version VARCHAR(32),
    observed_at     VARCHAR(32)  NOT NULL,
    PRIMARY KEY (event_id),
    CHECK (phase IN ('started', 'completed', 'error'))
);

CREATE INDEX IF NOT EXISTS idx_tb_tool_observation_time
    ON tb_tool_observation (tenant_id, app_id, observed_at);

CREATE INDEX IF NOT EXISTS idx_tb_tool_observation_call
    ON tb_tool_observation (tenant_id, app_id, call_id);

CREATE TABLE IF NOT EXISTS tb_tool_inventory (
    tenant_id           VARCHAR(64)  NOT NULL,
    app_id              VARCHAR(64)  NOT NULL,
    tool_name           VARCHAR(128) NOT NULL,
    mcp_name            VARCHAR(128),
    risk_class          VARCHAR(16)  NOT NULL DEFAULT 'low',
    matched_rules       VARCHAR(512),
    confidence          VARCHAR(16),
    recommended_mode    VARCHAR(8),
    rule_table_version  VARCHAR(32),
    package_version     VARCHAR(32),
    bound_mode          VARCHAR(8),
    first_seen          VARCHAR(32)  NOT NULL,
    last_seen           VARCHAR(32)  NOT NULL,
    PRIMARY KEY (tenant_id, app_id, tool_name),
    CHECK (risk_class IN ('low', 'medium', 'high'))
);

CREATE INDEX IF NOT EXISTS idx_tb_tool_inventory_mode
    ON tb_tool_inventory (tenant_id, app_id, recommended_mode);

CREATE TABLE IF NOT EXISTS tb_obs_app_liveness (
    tenant_id       VARCHAR(64)  NOT NULL,
    app_id          VARCHAR(64)  NOT NULL,
    device_id       VARCHAR(128) NOT NULL,
    last_seen       VARCHAR(32),
    last_event_ts   VARCHAR(32),
    dropped_total   INTEGER      NOT NULL DEFAULT 0,
    package_version VARCHAR(32),
    mode            VARCHAR(16),
    updated_at      VARCHAR(32),
    PRIMARY KEY (tenant_id, app_id, device_id)
);

-- Global evaluation integration settings (V21 mirror for SQLite/dev).
CREATE TABLE IF NOT EXISTS tb_evaluation_setting (
    id            TINYINT      NOT NULL PRIMARY KEY,
    enabled       BOOLEAN      NOT NULL,
    base_url      VARCHAR(512) NOT NULL,
    api_token_ct  TEXT         NULL,
    promo_enabled BOOLEAN      NOT NULL,
    promo_url     VARCHAR(512) NOT NULL,
    probe_tenants VARCHAR(1024) NOT NULL DEFAULT '',
    updated_at    TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_by    VARCHAR(128) NOT NULL
);

-- Evaluation one-click remediation current state (V39 mirror for SQLite/dev).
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

-- Agent kill switch state (V41 mirror for SQLite/dev).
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

CREATE INDEX IF NOT EXISTS idx_tb_agent_kill_states_status
    ON tb_agent_kill_states (tenant_id, status, updated_at);

-- Agent kill switch operation records (V42 mirror for SQLite/dev).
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

CREATE INDEX IF NOT EXISTS idx_tb_agent_kill_events_tenant_time
    ON tb_agent_kill_events (tenant_id, created_at);
