package io.virbius.engine.auth;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.Map;
import org.junit.jupiter.api.Test;

class AgentKillSwitchCacheTest {

    private static AgentKillSwitchCache cache(boolean enabled) {
        return new AgentKillSwitchCache(null, enabled, "states", "meta", 60);
    }

    @Test
    void disabledAlwaysAllows() {
        AgentKillSwitchCache c = cache(false);
        assertFalse(c.check("t1", "a1").blocked());
    }

    @Test
    void enabledWithoutSnapshotFailsClosed() {
        AgentKillSwitchCache c = cache(true);
        AgentKillSwitchCache.KillDecision d = c.check("t1", "a1");
        assertTrue(d.blocked());
        assertTrue(d.unavailable());
        assertEquals("kill_switch_state_unavailable", d.reason());
    }

    @Test
    void activeStateBlocksOnlyMatchingAgent() {
        AgentKillSwitchCache c = cache(true);
        c.applySnapshot(Map.of("t1|a1", new AgentKillSwitchCache.KillState(
                "t1", "a1", "active", 2, "stop_1")), true);
        AgentKillSwitchCache.KillDecision hit = c.check("t1", "a1");
        assertTrue(hit.blocked());
        assertFalse(hit.unavailable());
        assertEquals("stop_1", hit.stopId());
        assertFalse(c.check("t1", "a2").blocked());
        assertFalse(c.check("t2", "a1").blocked());
    }

    @Test
    void releasedTombstoneAllowsAgain() {
        AgentKillSwitchCache c = cache(true);
        c.applySnapshot(Map.of("t1|a1", new AgentKillSwitchCache.KillState(
                "t1", "a1", "released", 3, "stop_1")), true);
        assertFalse(c.check("t1", "a1").blocked());
    }
}
