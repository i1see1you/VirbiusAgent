package io.virbius.engine.eval;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.springframework.stereotype.Component;

@Component
public final class PromptAuditJsonParser {

    private static final Pattern SAFETY_PATTERN =
            Pattern.compile("Safety:\\s*(Safe|Unsafe|Controversial)", Pattern.CASE_INSENSITIVE);
    private static final Pattern CATEGORIES_PATTERN =
            Pattern.compile("Categories?\\s*:\\s*(.+)", Pattern.CASE_INSENSITIVE);

    private final ObjectMapper mapper;

    public PromptAuditJsonParser(ObjectMapper mapper) {
        this.mapper = mapper;
    }

    public PromptAuditResult parse(String raw) {
        if (raw == null || raw.isBlank()) {
            return PromptAuditResult.invalid("empty response");
        }
        String trimmed = raw.trim();

        // Try JSON format first (generic models that follow system prompt)
        JsonAttempt json = tryParseJson(trimmed);
        if (json.result() != null) {
            return json.result();
        }

        // Fallback to Qwen3Guard native format (Safety:/Categories:)
        PromptAuditResult qwen = tryParseQwen3Guard(trimmed);
        if (qwen != null) {
            return qwen;
        }

        // Never collapse an unparseable / out-of-contract response into a clean
        // miss: callers must be able to apply fail-open / fail-closed explicitly.
        String reason = json.error() != null ? json.error() : "unrecognized LLM response format";
        return PromptAuditResult.invalid(reason);
    }

    private JsonAttempt tryParseJson(String text) {
        int start = text.indexOf('{');
        if (start < 0) {
            return new JsonAttempt(null, null);
        }
        String slice = closeTruncatedJson(text.substring(start));
        int end = slice.lastIndexOf('}');
        if (end <= 0) {
            return new JsonAttempt(null, "unterminated JSON response");
        }
        try {
            JsonNode node = mapper.readTree(slice.substring(0, end + 1));
            if (!node.isObject() || !node.has("hit_rule")) {
                return new JsonAttempt(null, "missing hit_rule");
            }
            Boolean hit = parseHitRule(node.get("hit_rule"));
            if (hit == null) {
                return new JsonAttempt(null, "hit_rule must be a boolean");
            }
            if (!hit) {
                return new JsonAttempt(PromptAuditResult.clean(null, null), null);
            }

            String triggeredId = cleanTriggeredId(textValue(node.get("triggered_id")));
            String reason = textValue(node.get("reason"));
            // VirbiusGuard (V13) format carries the safety category in triggered_id and omits
            // reason. Normalize so downstream consumers reading reason still get the category.
            if ((reason == null || reason.isBlank()) && triggeredId != null) {
                reason = triggeredId;
            }
            // A positive hit without a category remains a HIT with a missing/unknown
            // category so callers keep the safety fallback rather than failing open.
            return new JsonAttempt(PromptAuditResult.hit(triggeredId, reason), null);
        } catch (Exception e) {
            return new JsonAttempt(null, "invalid JSON response");
        }
    }

    private static Boolean parseHitRule(JsonNode node) {
        if (node == null || node.isNull()) {
            return null;
        }
        if (node.isBoolean()) {
            return node.booleanValue();
        }
        if (node.isTextual()) {
            String value = node.asText().trim();
            if ("true".equalsIgnoreCase(value)) {
                return Boolean.TRUE;
            }
            if ("false".equalsIgnoreCase(value)) {
                return Boolean.FALSE;
            }
        }
        return null;
    }

    /** Null/none/blank sentinels mean "no triggered id"; non-text values are ignored. */
    private static String cleanTriggeredId(String value) {
        if (value == null) {
            return null;
        }
        if (value.isBlank()
                || "null".equalsIgnoreCase(value)
                || "none".equalsIgnoreCase(value)) {
            return null;
        }
        return value;
    }

    private static String textValue(JsonNode node) {
        if (node == null || node.isNull() || !node.isTextual()) {
            return null;
        }
        String value = node.asText().trim();
        return value.isEmpty() ? null : value;
    }

    /** Q4 GGUF often EOS before the closing quote/brace; close enough to parse. */
    static String closeTruncatedJson(String json) {
        StringBuilder sb = new StringBuilder(json.stripTrailing());
        int quotes = 0;
        boolean escape = false;
        for (int i = 0; i < sb.length(); i++) {
            char c = sb.charAt(i);
            if (escape) {
                escape = false;
                continue;
            }
            if (c == '\\') {
                escape = true;
                continue;
            }
            if (c == '"') {
                quotes++;
            }
        }
        if (quotes % 2 == 1) {
            sb.append('"');
        }
        int depth = 0;
        escape = false;
        boolean inString = false;
        for (int i = 0; i < sb.length(); i++) {
            char c = sb.charAt(i);
            if (escape) {
                escape = false;
                continue;
            }
            if (inString) {
                if (c == '\\') {
                    escape = true;
                } else if (c == '"') {
                    inString = false;
                }
                continue;
            }
            if (c == '"') {
                inString = true;
            } else if (c == '{') {
                depth++;
            } else if (c == '}') {
                depth--;
            }
        }
        while (depth > 0) {
            sb.append('}');
            depth--;
        }
        return sb.toString();
    }

    private static PromptAuditResult tryParseQwen3Guard(String text) {
        Matcher sm = SAFETY_PATTERN.matcher(text);
        if (!sm.find()) {
            return null;
        }
        String safetyLabel = sm.group(1);
        boolean hit = safetyLabel.equalsIgnoreCase("Unsafe")
                || safetyLabel.equalsIgnoreCase("Controversial");

        String category = null;
        Matcher cm = CATEGORIES_PATTERN.matcher(text);
        if (cm.find()) {
            String cats = cm.group(1).trim();
            for (String c : cats.split(",")) {
                String t = c.trim();
                if (!t.isEmpty() && !"None".equalsIgnoreCase(t)) {
                    category = t;
                    break;
                }
            }
        }
        String reason = category != null ? category : safetyLabel;
        return hit
                ? PromptAuditResult.hit("SYSTEM", reason)
                : PromptAuditResult.clean("SYSTEM", reason);
    }

    private record JsonAttempt(PromptAuditResult result, String error) {}

    public record PromptAuditResult(Status status, String triggeredId, String reason, String error) {

        public enum Status { HIT, CLEAN, INVALID }

        public boolean hitRule() {
            return status == Status.HIT;
        }

        public boolean isClean() {
            return status == Status.CLEAN;
        }

        public boolean isInvalid() {
            return status == Status.INVALID;
        }

        public static PromptAuditResult hit(String triggeredId, String reason) {
            return new PromptAuditResult(Status.HIT, triggeredId, reason, null);
        }

        public static PromptAuditResult clean(String triggeredId, String reason) {
            return new PromptAuditResult(Status.CLEAN, triggeredId, reason, null);
        }

        public static PromptAuditResult invalid(String error) {
            return new PromptAuditResult(Status.INVALID, null, null, error);
        }

        static PromptAuditResult miss() {
            return clean(null, null);
        }
    }
}
