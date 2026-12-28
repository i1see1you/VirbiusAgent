package io.virbius.policy.prompt;

import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.regex.Pattern;

/**
 * Single source of truth for the ten built-in prompt category labels and their
 * bound rule ids. Category labels are matched case-insensitively with collapsed
 * whitespace; matching never uses fuzzy/substring logic.
 */
public final class PromptCategoryCatalog {

    private static final Pattern WHITESPACE = Pattern.compile("\\s+");

    private static final Map<String, String> DEFAULTS;

    static {
        Map<String, String> m = new LinkedHashMap<>();
        m.put("Violent", "prompt-violent");
        m.put("Non-violent Illegal Acts", "prompt-illegal");
        m.put("Sexual Content or Sexual Acts", "prompt-sexual");
        m.put("PII", "prompt-pii");
        m.put("Suicide & Self-Harm", "prompt-self-harm");
        m.put("Unethical Acts", "prompt-unethical");
        m.put("Politically Sensitive Topics", "prompt-political");
        m.put("Copyright Violation", "prompt-copyright");
        m.put("Jailbreak", "prompt-jailbreak");
        m.put("Agent Tool Misuse", "prompt-agent");
        DEFAULTS = Collections.unmodifiableMap(m);
    }

    private PromptCategoryCatalog() {}

    public static Map<String, String> defaultMapping() {
        return DEFAULTS;
    }

    public static Set<String> ruleIds() {
        return Collections.unmodifiableSet(new LinkedHashSet<>(DEFAULTS.values()));
    }

    /** Normalizes a category label for lookup: trim/collapse whitespace, lowercase. */
    public static String normalizeKey(String raw) {
        if (raw == null) {
            return "";
        }
        return WHITESPACE.matcher(raw).replaceAll(" ").trim().toLowerCase(Locale.ROOT);
    }

    /** Case/whitespace-insensitive membership helper for detector category lists. */
    public static boolean matchesNormalized(Iterable<String> configured, String candidate) {
        String key = normalizeKey(candidate);
        if (key.isEmpty() || configured == null) {
            return false;
        }
        for (String item : configured) {
            if (key.equals(normalizeKey(item))) {
                return true;
            }
        }
        return false;
    }
}
