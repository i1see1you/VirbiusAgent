package io.virbius.control.service;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.times;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

import io.virbius.control.config.ControlJedisPools;
import io.virbius.control.domain.AgentKillState;
import io.virbius.control.repository.AgentKillHistoryRepository;
import io.virbius.control.repository.JdbcAgentKillStateRepository;
import io.virbius.policy.audit.AuditEventPublisher;
import java.util.Map;
import java.util.Optional;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.mockito.ArgumentCaptor;

class AgentKillSwitchServiceTest {

    private JdbcAgentKillStateRepository repository;
    private AgentKillHistoryRepository historyRepository;
    private AgentKillSwitchService service;

    @BeforeEach
    void setUp() {
        repository = mock(JdbcAgentKillStateRepository.class);
        historyRepository = mock(AgentKillHistoryRepository.class);
        ControlJedisPools pools = mock(ControlJedisPools.class);
        when(pools.pool()).thenReturn(Optional.empty());
        AuditEventPublisher publisher = mock(AuditEventPublisher.class);
        service = new AgentKillSwitchService(repository, historyRepository, pools, publisher);
    }

    @Test
    void killIsIdempotentWhileActiveAndReleaseAdvancesVersion() {
        when(repository.find("t1", "a1")).thenReturn(Optional.empty());
        Map<String, Object> first = service.kill("t1", "a1", "incident response");
        assertEquals("active", first.get("status"));
        assertEquals(1L, first.get("version"));
        assertTrue(first.containsKey("stop_id"));
        assertFalse((Boolean) first.get("published"));

        ArgumentCaptor<AgentKillState> saved = ArgumentCaptor.forClass(AgentKillState.class);
        verify(repository).save(saved.capture());
        AgentKillState killed = saved.getValue();
        when(repository.find("t1", "a1")).thenReturn(Optional.of(killed));

        Map<String, Object> dup = service.kill("t1", "a1", "another reason");
        assertEquals("already_active", dup.get("action"));
        assertEquals(killed.stopId(), dup.get("stop_id"));
        assertEquals(1L, dup.get("version"));
        verify(repository, times(1)).save(any());

        Map<String, Object> released = service.release("t1", "a1", "incident cleared");
        assertEquals("released", released.get("status"));
        assertEquals(2L, released.get("version"));
        verify(repository, times(2)).save(any());

        ArgumentCaptor<AgentKillState> last = ArgumentCaptor.forClass(AgentKillState.class);
        verify(repository, times(2)).save(last.capture());
        assertEquals(AgentKillState.STATUS_RELEASED, last.getValue().status());
        assertEquals(killed.stopId(), last.getValue().stopId());
    }

    @Test
    void releaseWithoutStateIsNoOp() {
        when(repository.find("t1", "a1")).thenReturn(Optional.empty());
        Map<String, Object> out = service.release("t1", "a1", "nothing to clear");
        assertEquals("released", out.get("status"));
        assertEquals(0L, out.get("version"));
        assertEquals("already_released", out.get("action"));
    }

    @Test
    void historyDelegatesToAuditRepository() {
        java.util.List<Map<String, Object>> rows = java.util.List.of(
                Map.of("app_id", "a1", "reason_code", "AGENT_KILL_ACTIVATED"));
        when(historyRepository.recent("t1", 25)).thenReturn(rows);
        assertEquals(rows, service.history("t1", 25));
        verify(historyRepository).recent("t1", 25);
    }
}
