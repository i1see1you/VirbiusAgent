package io.virbius.control.repository;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.Statement;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.datasource.SingleConnectionDataSource;

class AgentKillHistoryRepositoryTest {

    private AgentKillHistoryRepository repository;

    @BeforeEach
    void setUp() throws Exception {
        Connection conn = DriverManager.getConnection("jdbc:sqlite::memory:");
        try (Statement st = conn.createStatement()) {
            st.execute(
                    """
                    CREATE TABLE tb_agent_kill_events (
                        event_id VARCHAR(64) NOT NULL PRIMARY KEY,
                        tenant_id VARCHAR(64) NOT NULL,
                        app_id VARCHAR(128) NOT NULL,
                        stop_id VARCHAR(64) NOT NULL,
                        action VARCHAR(16) NOT NULL,
                        reason VARCHAR(512) NOT NULL,
                        operator_id VARCHAR(128) NOT NULL,
                        created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
                    )
                    """);
        }
        SingleConnectionDataSource ds = new SingleConnectionDataSource(conn, true);
        repository = new AgentKillHistoryRepository(new JdbcTemplate(ds));
    }

    @Test
    void recordAndRecentReturnTenantRecordsNewestFirst() {
        repository.record("t1", "app-1", "stop_1", "kill", "incident response",
                "admin-a", Instant.parse("2026-12-30T10:00:00Z"));
        repository.record("t1", "app-1", "stop_1", "release", "incident cleared",
                "admin-b", Instant.parse("2026-12-30T10:05:00Z"));
        repository.record("t2", "app-2", "stop_2", "kill", "other tenant",
                "admin-c", Instant.parse("2026-12-30T10:07:00Z"));

        List<Map<String, Object>> rows = repository.recent("t1", 50);
        assertEquals(2, rows.size());

        Map<String, Object> release = rows.get(0);
        assertEquals("release", release.get("operation"));
        assertEquals("AGENT_KILL_RELEASED", release.get("reason_code"));
        assertEquals("allow", release.get("effective_action"));
        assertEquals("app-1", release.get("app_id"));
        assertEquals("stop_1", release.get("stop_id"));
        assertEquals("incident cleared", release.get("reason"));
        assertEquals("admin-b", release.get("operator_id"));
        assertEquals("2026-12-30T10:05:00Z", release.get("intercepted_at"));

        Map<String, Object> kill = rows.get(1);
        assertEquals("kill", kill.get("operation"));
        assertEquals("AGENT_KILL_ACTIVATED", kill.get("reason_code"));
        assertEquals("block", kill.get("effective_action"));
        assertEquals("incident response", kill.get("reason"));
        assertEquals("admin-a", kill.get("operator_id"));
    }

    @Test
    void recentHonoursLimitAndExistsMatchesOperation() {
        repository.record("t1", "app-1", "stop_1", "kill", "incident response",
                "admin-a", Instant.parse("2026-12-30T10:00:00Z"));
        repository.record("t1", "app-1", "stop_1", "release", "incident cleared",
                "admin-b", Instant.parse("2026-12-30T10:05:00Z"));

        List<Map<String, Object>> rows = repository.recent("t1", 1);
        assertEquals(1, rows.size());
        assertEquals("release", rows.get(0).get("operation"));

        assertTrue(repository.exists("t1", "app-1", "stop_1", "kill"));
        assertTrue(repository.exists("t1", "app-1", "stop_1", "release"));
        assertFalse(repository.exists("t1", "app-1", "stop_other", "kill"));
        assertFalse(repository.exists("t2", "app-1", "stop_1", "kill"));
    }
}
