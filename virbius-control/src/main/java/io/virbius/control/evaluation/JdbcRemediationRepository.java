package io.virbius.control.evaluation;

import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.List;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Repository;

@Repository
public class JdbcRemediationRepository implements RemediationRepository {

    private final JdbcTemplate jdbc;

    public JdbcRemediationRepository(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    @Override
    public void upsert(Row row) {
        int updated = jdbc.update(
                """
                UPDATE tb_evaluation_remediation SET check_id=?, action_type=?, app_id_source=?,
                    target_id=?, apply_status=?, rollout_state=?, dispatch_status=?, payload_hash=?,
                    error=?, requested_by=?, updated_at=CURRENT_TIMESTAMP
                WHERE tenant_id=? AND report_id=? AND risk_id=? AND plan_id=? AND app_id=?
                """,
                row.checkId(), row.actionType(), row.appIdSource(), row.targetId(), row.applyStatus(),
                row.rolloutState(), row.dispatchStatus(), row.payloadHash(), row.error(),
                row.requestedBy(), row.tenantId(), row.reportId(), row.riskId(), row.planId(),
                row.appId());
        if (updated == 0) {
            jdbc.update(
                    """
                    INSERT INTO tb_evaluation_remediation (
                      remediation_id, tenant_id, report_id, risk_id, check_id, plan_id, action_type,
                      app_id, app_id_source, target_id, apply_status, rollout_state, dispatch_status,
                      payload_hash, error, requested_by)
                    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    """,
                    row.remediationId(), row.tenantId(), row.reportId(), row.riskId(), row.checkId(),
                    row.planId(), row.actionType(), row.appId(), row.appIdSource(), row.targetId(),
                    row.applyStatus(), row.rolloutState(), row.dispatchStatus(), row.payloadHash(),
                    row.error(), row.requestedBy());
        }
    }

    @Override
    public List<Row> list(String tenantId, String reportId) {
        return jdbc.query(
                """
                SELECT remediation_id, tenant_id, report_id, risk_id, check_id, plan_id, action_type,
                       app_id, app_id_source, target_id, apply_status, rollout_state, dispatch_status,
                       payload_hash, error, requested_by, created_at, updated_at
                FROM tb_evaluation_remediation
                WHERE tenant_id=? AND report_id=? ORDER BY created_at, remediation_id
                """,
                (rs, n) -> map(rs), tenantId, reportId);
    }

    private static Row map(ResultSet rs) throws SQLException {
        return new Row(rs.getString("remediation_id"), rs.getString("tenant_id"),
                rs.getString("report_id"), rs.getString("risk_id"), rs.getString("check_id"),
                rs.getString("plan_id"), rs.getString("action_type"), rs.getString("app_id"),
                rs.getString("app_id_source"), rs.getString("target_id"),
                rs.getString("apply_status"), rs.getString("rollout_state"),
                rs.getString("dispatch_status"), rs.getString("payload_hash"),
                rs.getString("error"), rs.getString("requested_by"),
                rs.getString("created_at"), rs.getString("updated_at"));
    }
}
