package io.virbius.policy;

import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import org.junit.jupiter.api.Test;

class BindScopeTest {

    @Test
    void globalAlwaysMatches() {
        MatchContext ctx = MatchContext.withBind("hi", "u1", null, null, null, null, "/v1/chat/completions");
        assertTrue(BindScope.matches("global", java.util.Map.of(), ctx));
    }

    @Test
    void toolExactMatch() {
        MatchContext ctx = MatchContext.forToolCall("hi", "u1", null, null, null, java.util.Map.of("app_id", "test"), "read_file");
        assertTrue(BindScope.matches("tool", java.util.Map.of("tool_names", java.util.List.of("read_file")), ctx));
        assertFalse(BindScope.matches("tool", java.util.Map.of("tool_names", java.util.List.of("write_file")), ctx));
    }

    @Test
    void toolWildcard() {
        MatchContext ctx = MatchContext.forToolCall("hi", "u1", null, null, null, java.util.Map.of("app_id", "test"), "any_tool");
        assertTrue(BindScope.matches("tool", java.util.Map.of("tool_names", java.util.List.of("*")), ctx));
    }

    @Test
    void toolNoToolNamesPassesIfNoAppIds() {
        MatchContext ctx = MatchContext.forToolCall("hi", "u1", null, null, null, java.util.Map.of("app_id", "test"), "read_file");
        assertTrue(BindScope.matches("tool", java.util.Map.of(), ctx));
    }

    @Test
    void toolMissingContextToolName() {
        MatchContext ctx = MatchContext.forToolCall("hi", "u1", null, null, null, java.util.Map.of("app_id", "test"), "");
        assertTrue(BindScope.matches("tool", java.util.Map.of(), ctx));
    }

    @Test
    void toolWithAppIdsFilter() {
        MatchContext ctx = MatchContext.forToolCall("hi", "u1", null, null, null, java.util.Map.of("app_id", "medical-prod"), "read_file");
        assertTrue(BindScope.matches("tool", java.util.Map.of("tool_names", java.util.List.of("read_file"), "app_ids", java.util.List.of("beta", "medical-prod")), ctx));
        assertFalse(BindScope.matches("tool", java.util.Map.of("tool_names", java.util.List.of("read_file"), "app_ids", java.util.List.of("beta")), ctx));
    }

    @Test
    void serviceMatchesAppIds() {
        MatchContext ctx = MatchContext.withBind(
                "hi", "u1", null, null, null, java.util.Map.of("app_id", "medical-prod"), "/v1/chat/completions");
        assertTrue(BindScope.matches(
                "service", java.util.Map.of("app_ids", java.util.List.of("beta", "medical-prod")), ctx));
        assertFalse(BindScope.matches("service", java.util.Map.of("app_ids", java.util.List.of("beta")), ctx));
    }

    @Test
    void rolesAreOrthogonalToToolBinding() {
        java.util.Map<String, Object> scope = java.util.Map.of(
                "bind_scope", "tool",
                "bind_ref", java.util.Map.of("tool_names", java.util.List.of("read_file")),
                "roles", java.util.List.of("input", "tool_call"));
        MatchContext input = MatchContext.forToolCall(
                "hi", null, null, null, null,
                java.util.Map.of("role", "input"), "read_file");
        MatchContext output = MatchContext.forToolCall(
                "hi", null, null, null, null,
                java.util.Map.of("role", "output"), "read_file");

        assertTrue(BindScope.matchesScope(scope, input));
        assertFalse(BindScope.matchesScope(scope, output));
    }

    @Test
    void missingRoleDefaultsToToolCall() {
        java.util.Map<String, Object> scope = java.util.Map.of(
                "roles", java.util.List.of("tool_call"));
        MatchContext legacy = MatchContext.forToolCall(
                "hi", null, null, null, null, java.util.Map.of(), "read_file");
        assertTrue(BindScope.matchesScope(scope, legacy));
    }

    @Test
    void emptyRolesNeverMatch() {
        MatchContext ctx = MatchContext.forToolCall(
                "hi", null, null, null, null,
                java.util.Map.of("role", "input"), "read_file");
        assertFalse(BindScope.matchesScope(
                java.util.Map.of("roles", java.util.List.of()), ctx));
    }

    @Test
    void patternCoversPrefixAndExact() {
        assertTrue(BindScope.patternCovers("/v1/chat/*", "/v1/chat/completions"));
        assertTrue(BindScope.patternCovers("/v1/chat/*", "/v1/chat/*"));
        assertTrue(BindScope.patternCovers("/v1/*", "/v1/chat/*"));
        assertFalse(BindScope.patternCovers("/v1/chat/completions", "/v1/chat/*"));
        assertFalse(BindScope.patternCovers("/v1/chat/*", "/v1/*"));
    }

    @Test
    void coveredByAnyGatewayList() {
        assertTrue(BindScope.coveredByAny(
                "/v1/chat/completions", java.util.List.of("/v1/other", "/v1/chat/*")));
        assertFalse(BindScope.coveredByAny("/v1/embeddings", java.util.List.of("/v1/chat/*")));
    }
}
