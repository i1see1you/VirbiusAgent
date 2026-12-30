package io.virbius.control.repository;

import io.virbius.control.domain.AgentKillState;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Timestamp;
import java.time.Instant;
import java.util.List;
import java.util.Optional;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.core.RowMapper;
import org.springframework.stereotype.Repository;

@Repository
public class JdbcAgentKillStateRepository {

    private static final RowMapper<AgentKillState> MAPPER = JdbcAgentKillStateRepository::mapRow;

    private final JdbcTemplate jdbc;

    public JdbcAgentKillStateRepository(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    private static AgentKillState mapRow(ResultSet rs, int rowNum) throws SQLException {
        Timestamp ts = rs.getTimestamp("updated_at");
        return new AgentKillState(
                rs.getString("tenant_id"),
                rs.getString("app_id"),
                rs.getString("status"),
                rs.getLong("version"),
                rs.getString("stop_id"),
                rs.getString("reason"),
                rs.getString("operator_id"),
                ts != null ? ts.toInstant() : Instant.EPOCH);
    }

    public Optional<AgentKillState> find(String tenantId, String appId) {
        List<AgentKillState> rows = jdbc.query(
                """
                SELECT tenant_id, app_id, status, version, stop_id, reason, operator_id, updated_at
                FROM tb_agent_kill_states
                WHERE tenant_id = ? AND app_id = ?
                """,
                MAPPER, tenantId, appId);
        return rows.isEmpty() ? Optional.empty() : Optional.of(rows.get(0));
    }

    public List<AgentKillState> listByTenant(String tenantId, String status) {
        if (status == null || status.isBlank()) {
            return jdbc.query(
                    """
                    SELECT tenant_id, app_id, status, version, stop_id, reason, operator_id, updated_at
                    FROM tb_agent_kill_states
                    WHERE tenant_id = ?
                    ORDER BY updated_at DESC, app_id ASC
                    """,
                    MAPPER, tenantId);
        }
        return jdbc.query(
                """
                SELECT tenant_id, app_id, status, version, stop_id, reason, operator_id, updated_at
                FROM tb_agent_kill_states
                WHERE tenant_id = ? AND status = ?
                ORDER BY updated_at DESC, app_id ASC
                """,
                MAPPER, tenantId, status);
    }

    public List<AgentKillState> listAll() {
        return jdbc.query(
                """
                SELECT tenant_id, app_id, status, version, stop_id, reason, operator_id, updated_at
                FROM tb_agent_kill_states
                ORDER BY tenant_id ASC, app_id ASC
                """,
                MAPPER);
    }

    public void save(AgentKillState state) {
        int updated = jdbc.update(
                """
                UPDATE tb_agent_kill_states
                SET status = ?, version = ?, stop_id = ?, reason = ?, operator_id = ?, updated_at = ?
                WHERE tenant_id = ? AND app_id = ?
                """,
                state.status(),
                state.version(),
                state.stopId(),
                state.reason(),
                state.operatorId(),
                Timestamp.from(state.updatedAt()),
                state.tenantId(),
                state.appId());
        if (updated > 0) {
            return;
        }
        jdbc.update(
                """
                INSERT INTO tb_agent_kill_states
                    (tenant_id, app_id, status, version, stop_id, reason, operator_id, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                state.tenantId(),
                state.appId(),
                state.status(),
                state.version(),
                state.stopId(),
                state.reason(),
                state.operatorId(),
                Timestamp.from(state.updatedAt()));
    }
}
