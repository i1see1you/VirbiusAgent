package io.virbius.engine.eval;

import io.virbius.engine.config.PromptLlmProperties;
import io.virbius.policy.prompt.PromptCategoryCatalog;
import java.util.LinkedHashMap;
import java.util.Map;
import org.springframework.stereotype.Component;

/**
 * Normalized category-label lookup shared by category evaluation and simulation.
 *
 * <p>Seeds the ten canonical categories from {@link PromptCategoryCatalog} and
 * overlays configured labels (case/whitespace insensitive). Configured values
 * must target one of the built-in category rule ids; invalid mappings fail at
 * startup so a category cannot silently resolve to a dead rule.
 */
@Component
public class PromptCategoryResolver {

    private final Map<String, ResolvedCategory> byNormalizedLabel;

    public PromptCategoryResolver(PromptLlmProperties props) {
        Map<String, ResolvedCategory> map = new LinkedHashMap<>();
        PromptCategoryCatalog.defaultMapping().forEach((label, ruleId) ->
                map.put(PromptCategoryCatalog.normalizeKey(label), new ResolvedCategory(label, ruleId)));

        Map<String, String> configured = props != null ? props.categoryRuleMapping() : null;
        if (configured != null) {
            for (Map.Entry<String, String> entry : configured.entrySet()) {
                String label = entry.getKey() == null ? "" : entry.getKey().trim();
                if (label.isEmpty()) {
                    throw new IllegalStateException(
                            "virbius.prompt-llm.category-rule-mapping contains a blank category label");
                }
                String ruleId = entry.getValue() == null ? "" : entry.getValue().trim();
                if (!PromptCategoryCatalog.ruleIds().contains(ruleId)) {
                    throw new IllegalStateException(
                            "virbius.prompt-llm.category-rule-mapping maps '" + label
                                    + "' to invalid rule_id '" + entry.getValue()
                                    + "'; expected one of " + PromptCategoryCatalog.ruleIds());
                }
                map.put(PromptCategoryCatalog.normalizeKey(label), new ResolvedCategory(label, ruleId));
            }
        }
        this.byNormalizedLabel = Map.copyOf(map);
    }

    /**
     * Resolves the model's category label (reason first, then triggered_id).
     *
     * @return null when the label is not in the catalog (truly unknown category)
     */
    public ResolvedCategory resolve(String reason, String triggeredId) {
        ResolvedCategory hit = lookup(reason);
        if (hit != null) {
            return hit;
        }
        return lookup(triggeredId);
    }

    private ResolvedCategory lookup(String raw) {
        String key = PromptCategoryCatalog.normalizeKey(raw);
        if (key.isEmpty()) {
            return null;
        }
        return byNormalizedLabel.get(key);
    }

    public record ResolvedCategory(String label, String ruleId) {}
}
