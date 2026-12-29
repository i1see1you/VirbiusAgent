package io.virbius.engine.api;

import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.when;

import io.virbius.engine.cache.RuleCache;
import io.virbius.engine.cache.RuleEntry;
import io.virbius.engine.eval.SessionRiskManager;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import org.junit.jupiter.api.Test;

class FalcoAlertControllerTest {

    private final RuleCache ruleCache = mock(RuleCache.class);
    private final FalcoAlertController controller = new FalcoAlertController(
            mock(SessionRiskManager.class), Optional.empty(), ruleCache);

    @Test
    void globalFalcoRulePassesEvenWhenScopeCarriesLegacyRoles() {
        when(ruleCache.get("default", "r-global"))
                .thenReturn(rule(Map.of(
                        "bind_scope", "global",
                        "roles", List.of("input"))));

        assertTrue(controller.shouldProcessAlert("default", "r-global", null));
    }

    @Test
    void serviceFalcoRuleMatchesOnlyBoundAppIdsAndIgnoresRoles() {
        when(ruleCache.get("default", "r-service"))
                .thenReturn(rule(Map.of(
                        "bind_scope", "service",
                        "bind_ref", Map.of("app_ids", List.of("app-a")),
                        "roles", List.of("output"))));

        assertTrue(controller.shouldProcessAlert("default", "r-service", "app-a"));
        assertFalse(controller.shouldProcessAlert("default", "r-service", "app-b"));
        assertFalse(controller.shouldProcessAlert("default", "r-service", null));
    }

    private static RuleEntry rule(Map<String, Object> scope) {
        return new RuleEntry(
                "default", "falco-rule", 1, "falco", "falco", "FALCO",
                100, "deny", "full", 0, "full", "body", scope, false, null);
    }
}
