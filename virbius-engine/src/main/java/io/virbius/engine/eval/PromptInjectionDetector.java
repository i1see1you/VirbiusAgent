package io.virbius.engine.eval;

import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import io.virbius.engine.config.GuardDetectProperties;
import io.virbius.engine.eval.PromptAuditJsonParser.PromptAuditResult;
import io.virbius.policy.prompt.PromptCategoryCatalog;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Component;

/**
 * Detects prompt injection / jailbreak attempts in attachment chunks and
 * memory-write content. Main `/v1/evaluate` content classification is owned by
 * {@link PromptRunner}'s explicit category rules, so this detector is not a
 * hidden second guard call in that pipeline.
 *
 * <p>Uses a single-tier strategy:
 * <ol>
 *   <li><b>LLM detection</b>: VirbiusGuard (virbiusguard) model for semantic injection detection</li>
 * </ol>
 *
 * <p>The VirbiusGuard model provides superior semantic detection compared to regex
 * pattern matching, covering injection variants, obfuscation, and novel attack
 * patterns that fixed regex rules cannot capture.
 *
 * <p>Reuses {@link PromptLlmClient} and {@link PromptAuditJsonParser} from the existing
 * prompt runtime infrastructure, but with an injection-specific system prompt.
 */
@Component
public class PromptInjectionDetector {

    private static final Logger log = LoggerFactory.getLogger(PromptInjectionDetector.class);

    private final GuardDetectProperties guardProps;
    private final PromptLlmClient llmClient;
    private final PromptAuditJsonParser auditParser;
    private final MeterRegistry meterRegistry;

    public PromptInjectionDetector(
            GuardDetectProperties guardProps,
            PromptLlmClient llmClient,
            PromptAuditJsonParser auditParser,
            MeterRegistry meterRegistry) {
        this.guardProps = guardProps;
        this.llmClient = llmClient;
        this.auditParser = auditParser;
        this.meterRegistry = meterRegistry;
    }

    /**
     * Detect prompt injection in user input text.
     *
     * @param text the attachment chunk or memory content to check
     * @return detection result with hit status, matched pattern, and risk delta
     */
    public InjectionDetectionResult detect(String text) {
        if (!guardProps.injectionEnabled()) {
            return InjectionDetectionResult.clean();
        }
        if (text == null || text.isBlank()) {
            return InjectionDetectionResult.clean();
        }

        // LLM-based semantic detection via guard model
        PromptLlmClient.CompleteResult result =
                llmClient.completeDetail(guardProps.injectionSystemPrompt(), text);

        boolean hasError = result.error() != null && !result.error().isBlank();
        boolean emptyContent = result.content() == null || result.content().isBlank();
        if (hasError || emptyContent) {
            String kind = hasError ? "llm_error" : "empty";
            boolean failOpen = guardProps.failOpen();
            meterFailure(kind, failOpen);
            if (failOpen) {
                log.warn("injection-detect LLM unavailable kind={}; fail-open", kind);
                return InjectionDetectionResult.clean();
            }
            return new InjectionDetectionResult(true, "llm_unavailable", 15, "fail_closed:llm_unavailable");
        }

        PromptAuditResult audit = auditParser.parse(result.content());
        if (audit.isInvalid()) {
            boolean failOpen = guardProps.failOpen();
            meterFailure("parse_error", failOpen);
            log.warn("injection-detect LLM response invalid error={}; fail-open={}",
                    audit.error(), failOpen);
            if (failOpen) {
                return InjectionDetectionResult.clean();
            }
            return new InjectionDetectionResult(true, "llm_unavailable", 15, "fail_closed:llm_parse_error");
        }
        if (!audit.hitRule()) {
            return InjectionDetectionResult.clean();
        }

        // Attachment/memory policy: some categories the model flags are not
        // injection — user-provided PII (DLP/masking's job) and
        // phrasing (only meaningful once a tool call exists) are ignored here.
        if (isExcludedCategory(audit)) {
            log.info("injection-detect hit ignored (excluded attachment/memory category): category={}",
                    audit.triggeredId() != null ? audit.triggeredId() : audit.reason());
            return InjectionDetectionResult.clean();
        }

        String reason = audit.reason() != null ? audit.reason() : "llm_injection_detected";
        return new InjectionDetectionResult(true, reason, 30, "llm:" + reason);
    }

    /**
     * A hit is ignored when its category is configured in
     * {@code injection-exclude-categories}. Mirrors
     * {@link StiTaintDetector}'s category check so input and tool gates share
     * one shape: match either the structured {@code triggered_id} or the
     * normalized {@code reason} (the parser folds {@code triggered_id} into
     * {@code reason} when the former is absent).
     */
    private boolean isExcludedCategory(PromptAuditResult audit) {
        var excluded = guardProps.injectionExcludeCategories();
        return PromptCategoryCatalog.matchesNormalized(excluded, audit.triggeredId())
                || PromptCategoryCatalog.matchesNormalized(excluded, audit.reason());
    }

    private void meterFailure(String kind, boolean failOpen) {
        Counter.builder("virbius.guard_detector.failures")
                .tag("detector", "prompt_injection")
                .tag("kind", kind)
                .tag("policy", failOpen ? "fail_open" : "fail_closed")
                .register(meterRegistry)
                .increment();
    }

    /**
     * Detection result for prompt injection.
     *
     * @param hit whether injection was detected
     * @param matchedPattern the pattern that matched (LLM-detected category)
     * @param riskDelta risk score increment to apply to the session
     * @param auditDetail detail string for audit logging
     */
    public record InjectionDetectionResult(
            boolean hit,
            String matchedPattern,
            int riskDelta,
            String auditDetail) {

        static InjectionDetectionResult clean() {
            return new InjectionDetectionResult(false, null, 0, null);
        }
    }
}
