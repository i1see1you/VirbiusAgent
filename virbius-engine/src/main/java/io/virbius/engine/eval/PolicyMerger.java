package io.virbius.engine.eval;

import io.virbius.engine.cache.RuleCache;
import io.virbius.engine.cache.RuleEntry;
import io.virbius.policy.ActionMerge;
import io.virbius.policy.IntentAction;
import java.util.ArrayList;
import java.util.List;
import org.springframework.stereotype.Component;

@Component
public class PolicyMerger {

    private final RuleCache cache;

    public PolicyMerger(RuleCache cache) {
        this.cache = cache;
    }

    public PolicyMergeResult merge(String tenantId, String sessionId, List<SignalDto> signals) {
        List<ActionMerge.RuleHit> hits = new ArrayList<>();
        for (SignalDto s : signals) {
            hits.add(resolveHit(tenantId, s));
        }
        ActionMerge.MergeResult merged = ActionMerge.merge(hits, sessionId);
        String enforceMode = merged.primary() != null ? merged.primary().enforceMode() : "dry_run";
        EngineDecisionDto decision =
                new EngineDecisionDto(merged.effectiveAction(), merged.maxRiskScore(), enforceMode, merged.suppressed());
        SignalDto primarySignal = merged.primary() != null ? toPrimarySignal(merged.primary()) : null;
        return new PolicyMergeResult(decision, primarySignal);
    }

    /**
     * True when the signal's hit is actually enforced for this session (full,
     * or canary with the session in bucket). Shares the exact field-resolution
     * and bucket logic used by {@link #merge}.
     */
    public boolean isEffectivelyEnforced(String tenantId, SignalDto s, String sessionId) {
        ActionMerge.RuleHit hit = resolveHit(tenantId, s);
        return ActionMerge.isEffectivelyEnforced(hit.enforceMode(), hit.canaryPercent(), sessionId);
    }

    private ActionMerge.RuleHit resolveHit(String tenantId, SignalDto s) {
        String intent = s.intentAction();
        String enforce = s.enforceMode();
        Integer canary = s.canaryPercent();
        if (intent == null || intent.isBlank()
                || enforce == null || enforce.isBlank()
                || canary == null) {
            RuleEntry rule = cache.get(tenantId, s.ruleId());
            if (rule != null) {
                if (intent == null || intent.isBlank()) {
                    intent = rule.intentAction();
                }
                if (enforce == null || enforce.isBlank()) {
                    enforce = rule.enforceMode();
                }
                if (canary == null && rule.canaryPercent() > 0) {
                    canary = rule.canaryPercent();
                }
            }
        }
        intent = IntentAction.normalize(intent, (int) s.score());
        enforce = enforce != null && !enforce.isBlank() ? enforce : "dry_run";
        return new ActionMerge.RuleHit(
                s.ruleId(),
                s.ruleRevision(),
                s.reasonCode(),
                (int) s.score(),
                intent,
                enforce,
                canary);
    }

    private static SignalDto toPrimarySignal(ActionMerge.RuleHit hit) {
        return new SignalDto(
                hit.ruleId(),
                hit.ruleRevision(),
                "cloud",
                "cloud",
                hit.riskScore(),
                hit.reasonCode(),
                hit.intentAction(),
                hit.enforceMode(),
                hit.canaryPercent(),
                null);
    }

    public record PolicyMergeResult(EngineDecisionDto decision, SignalDto primarySignal) {}
}
