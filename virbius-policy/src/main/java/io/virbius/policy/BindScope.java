package io.virbius.policy;

import com.fasterxml.jackson.databind.JsonNode;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/** Rule binding: global / service / tool, plus an orthogonal evaluate-role filter. */
public final class BindScope {

    public static final String GLOBAL = "global";
    public static final String SERVICE = "service";
    public static final String TOOL = "tool";

    private BindScope() {}

    public static String scopeFromRuleScope(Map<String, Object> scope) {
        if (scope == null || scope.isEmpty()) {
            return GLOBAL;
        }
        Object raw = scope.get("bind_scope");
        if (raw instanceof String s && !s.isBlank()) {
            return s.trim().toLowerCase(Locale.ROOT);
        }
        return GLOBAL;
    }

    @SuppressWarnings("unchecked")
    public static Map<String, Object> bindRefFromScope(Map<String, Object> scope) {
        if (scope == null) {
            return Map.of();
        }
        Object ref = scope.get("bind_ref");
        if (ref instanceof Map<?, ?> m) {
            Map<String, Object> out = new LinkedHashMap<>();
            for (Map.Entry<?, ?> e : m.entrySet()) {
                if (e.getKey() != null && e.getValue() != null) {
                    out.put(String.valueOf(e.getKey()), e.getValue());
                }
            }
            return out;
        }
        return Map.of();
    }

    public static boolean matches(JsonNode body, MatchContext ctx) {
        if (body == null) {
            return true;
        }
        if (!matchesRoles(body.get("roles"), ctx)) {
            return false;
        }
        String scope = text(body, "bind_scope");
        if (scope == null || scope.isBlank()) {
            scope = GLOBAL;
        }
        JsonNode ref = body.get("bind_ref");
        return matches(scope, ref, ctx);
    }

    /** Match the complete scope object, including the optional roles filter. */
    public static boolean matchesScope(Map<String, Object> scope, MatchContext ctx) {
        if (scope == null || scope.isEmpty()) {
            return true;
        }
        return matches(JsonMapperHelper.toJsonNode(scope), ctx);
    }

    private static boolean matchesRoles(JsonNode rolesNode, MatchContext ctx) {
        if (rolesNode == null || rolesNode.isNull()) {
            return true;
        }
        List<String> roles = stringList(rolesNode);
        if (roles.isEmpty()) {
            return false;
        }
        String role = ctx != null && ctx.vars() != null ? ctx.vars().get("role") : null;
        if (role == null || role.isBlank()) {
            role = "tool_call";
        }
        String normalized = role.trim().toLowerCase(Locale.ROOT);
        return roles.stream().anyMatch(r -> normalized.equals(r.trim().toLowerCase(Locale.ROOT)));
    }

    public static boolean matches(String bindScope, Map<String, Object> bindRef, MatchContext ctx) {
        JsonNode refNode = bindRef == null || bindRef.isEmpty() ? null : JsonMapperHelper.toJsonNode(bindRef);
        return matches(bindScope, refNode, ctx);
    }

    public static boolean matches(String bindScope, JsonNode bindRef, MatchContext ctx) {
        String scope = bindScope != null ? bindScope.trim().toLowerCase(Locale.ROOT) : GLOBAL;
        return switch (scope) {
            case SERVICE -> matchesService(bindRef, ctx);
            case TOOL -> matchesTool(bindRef, ctx);
            default -> true;
        };
    }

    private static boolean matchesService(JsonNode ref, MatchContext ctx) {
        if (ref == null || ref.isEmpty()) {
            return false;
        }
        List<String> appIds = stringList(ref.get("app_ids"));
        if (appIds.isEmpty()) {
            return false;
        }
        String appId = ctx.vars() != null ? ctx.vars().get("app_id") : null;
        if (appId == null || appId.isBlank()) {
            return false;
        }
        for (String id : appIds) {
            if (appId.equals(id)) {
                return true;
            }
        }
        return false;
    }

    private static boolean matchesTool(JsonNode ref, MatchContext ctx) {
        if (ref != null) {
            List<String> toolNames = stringList(ref.get("tool_names"));
            if (!toolNames.isEmpty()) {
                String toolName = ctx.toolName();
                if (toolName == null || toolName.isBlank()) {
                    return false;
                }
                if (toolNames.stream().noneMatch(t -> "*".equals(t) || toolName.equals(t))) {
                    return false;
                }
            }
            List<String> mcpServers = stringList(ref.get("mcp_servers"));
            if (!mcpServers.isEmpty()) {
                String upstreamId = ctx.upstreamId();
                if (upstreamId == null || upstreamId.isBlank()
                        || mcpServers.stream().noneMatch(id -> "*".equals(id) || upstreamId.equals(id))) {
                    return false;
                }
            }
            List<String> appIds = stringList(ref.get("app_ids"));
            if (!appIds.isEmpty()) {
                String appId = ctx.vars() != null ? ctx.vars().get("app_id") : null;
                if (appId == null || appId.isBlank()) {
                    return false;
                }
                if (appIds.stream().noneMatch(id -> appId.equals(id))) {
                    return false;
                }
            }
        }
        return true;
    }

    /** Validates URI pattern grammar used by gateway.routes. */
    public static void validateUriPattern(String pattern) {
        if (pattern == null || pattern.isBlank()) {
            throw new IllegalArgumentException("uri pattern required");
        }
        String pat = pattern.trim();
        if (!pat.startsWith("/")) {
            throw new IllegalArgumentException("uri pattern must start with /: " + pattern);
        }
        int star = pat.indexOf('*');
        if (star >= 0 && star != pat.length() - 1) {
            throw new IllegalArgumentException("uri wildcard * allowed only as suffix: " + pattern);
        }
        if (pat.contains("**")) {
            throw new IllegalArgumentException("uri pattern must not contain **: " + pattern);
        }
    }

    /**
     * True when every request path matching {@code rulePattern} would also match {@code gatewayPattern}
     * (gateway entry covers the rule URI constraint).
     */
    public static boolean patternCovers(String gatewayPattern, String rulePattern) {
        validateUriPattern(gatewayPattern);
        validateUriPattern(rulePattern);
        String g = normalizeUri(gatewayPattern);
        String r = normalizeUri(rulePattern);
        if (g == null || r == null) {
            return false;
        }
        boolean gWildcard = g.endsWith("*");
        boolean rWildcard = r.endsWith("*");
        if (!rWildcard) {
            return uriMatches(r, g);
        }
        if (!gWildcard) {
            return false;
        }
        String gPrefix = g.substring(0, g.length() - 1);
        String rPrefix = r.substring(0, r.length() - 1);
        return rPrefix.startsWith(gPrefix);
    }

    public static boolean coveredByAny(String rulePattern, List<String> gatewayPatterns) {
        if (gatewayPatterns == null || gatewayPatterns.isEmpty()) {
            return false;
        }
        for (String gatewayPattern : gatewayPatterns) {
            if (gatewayPattern != null && patternCovers(gatewayPattern, rulePattern)) {
                return true;
            }
        }
        return false;
    }

    public static boolean uriMatches(String routeUri, String pattern) {
        if (routeUri == null || pattern == null || pattern.isBlank()) {
            return false;
        }
        String uri = normalizeUri(routeUri);
        String pat = normalizeUri(pattern);
        if (uri == null || pat == null) {
            return false;
        }
        if (pat.endsWith("*")) {
            String prefix = pat.substring(0, pat.length() - 1);
            return uri.startsWith(prefix);
        }
        return uri.equals(pat);
    }

    public static String normalizeUri(String raw) {
        if (raw == null) {
            return null;
        }
        String s = raw.trim();
        if (s.isEmpty()) {
            return null;
        }
        int q = s.indexOf('?');
        if (q >= 0) {
            s = s.substring(0, q);
        }
        int hash = s.indexOf('#');
        if (hash >= 0) {
            s = s.substring(0, hash);
        }
        if (!s.startsWith("/")) {
            s = "/" + s;
        }
        return s;
    }

    private static List<String> stringList(JsonNode node) {
        List<String> out = new ArrayList<>();
        if (node == null || !node.isArray()) {
            return out;
        }
        for (JsonNode item : node) {
            if (item.isTextual() && !item.asText().isBlank()) {
                out.add(item.asText());
            }
        }
        return out;
    }

    private static String text(JsonNode node, String field) {
        JsonNode n = node.get(field);
        return n != null && !n.isNull() ? n.asText() : null;
    }

    /** Minimal map→JsonNode without pulling ObjectMapper into hot path callers. */
    static final class JsonMapperHelper {
        private static final com.fasterxml.jackson.databind.ObjectMapper MAPPER =
                new com.fasterxml.jackson.databind.ObjectMapper();

        static JsonNode toJsonNode(Map<String, Object> map) {
            return MAPPER.valueToTree(map);
        }
    }
}
