package io.virbius.control.repository;

import java.sql.Timestamp;
import java.time.Instant;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Repository;

/**
 * Synchronous operation journal for the Agent kill switch.
 *
 * <p>Kill/release transitions are persisted here in the same DB transaction as
 * the current-state row, so the operator record list is immediately available
 * even when Kafka audit ingestion is down or delayed. The Kafka audit events
 * remain the compliance trail.
 */
@Repository
public class AgentKillHistoryRepository {

    private static final int DEFAULT_LIMIT = 100;
    private static final int MAX_LIMIT = 500;

    private final JdbcTemplate jdbc;

    public AgentKillHistoryRepository(JdbcTemplate jdbc) {
        this.jdbc = jdbc;
    }

    public void record(String tenantId, String appId, String stopId, String action,
                       String reason, String operatorId, Instant createdAt) {
        jdbc.update(
                """
                INSERT INTO tb_agent_kill_events
                    (event_id, tenant_id, app_id, stop_id, action, reason, operator_id, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                UUID.randomUUID().toString(),
                tenantId,
                appId,
                stopId,
                action,
                reason,
                operatorId,
                Timestamp.from(createdAt != null ? createdAt : Instant.now()));
    }

    public boolean exists(String tenantId, String appId, String stopId, String action) {
        Integer count = jdbc.queryForObject(
                """
                SELECT COUNT(*) FROM tb_agent_kill_events
                WHERE tenant_id = ? AND app_id = ? AND stop_id = ? AND action = ?
                """,
                Integer.class,
                tenantId,
                appId,
                stopId,
                action);
        return count != null && count > 0;
    }

    public List<Map<String, Object>> recent(String tenantId, int limit) {
        int safeLimit = limit <= 0 ? DEFAULT_LIMIT : Math.min(limit, MAX_LIMIT);
        return jdbc.query(
                """
                SELECT event_id, tenant_id, app_id, stop_id, action, reason,
                       operator_id, created_at
                FROM tb_agent_kill_events
                WHERE tenant_id = ?
                ORDER BY created_at DESC, event_id DESC
                LIMIT ?
                """,
                (rs, rowNum) -> {
                    Map<String, Object> out = new LinkedHashMap<>();
                    String action = rs.getString("action");
                    Timestamp ts = rs.getTimestamp("created_at");
                    String createdAt = ts != null ? ts.toInstant().toString() : rs.getString("created_at");
                    out.put("event_id", rs.getString("event_id"));
                    out.put("trace_id", rs.getString("stop_id"));
                    out.put("tenant_id", rs.getString("tenant_id"));
                    out.put("app_id", rs.getString("app_id"));
                    out.put("stop_id", rs.getString("stop_id"));
                    out.put("operation", action);
                    out.put("reason_code", reasonCodeOf(action));
                    out.put("effective_action", "kill".equals(action) ? "block" : "allow");
                    out.put("reason", rs.getString("reason"));
                    out.put("operator_id", rs.getString("operator_id"));
                    out.put("intercepted_at", createdAt);
                    return out;
                },
                tenantId,
                safeLimit);
    }

    private static String reasonCodeOf(String action) {
        if ("kill".equals(action)) {
            return "AGENT_KILL_ACTIVATED";
        }
        if ("release".equals(action)) {
            return "AGENT_KILL_RELEASED";
        }
        return "AGENT_KILL";
    }
}
