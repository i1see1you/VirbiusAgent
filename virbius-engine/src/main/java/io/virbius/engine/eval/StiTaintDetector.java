package io.virbius.engine.eval;

import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import io.virbius.engine.config.GuardDetectProperties;
import io.virbius.engine.eval.PromptAuditJsonParser.PromptAuditResult;
import io.virbius.policy.prompt.PromptCategoryCatalog;
import java.util.Locale;
import java.util.Set;
import java.util.stream.Collectors;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Component;

/**
 * Semantic Taint Inspection (STI Taint) detector for tool return values.
 *
 * <p>Detects prompt injection embedded in tool results (e.g., malicious web page content,
 * tampered file content) that could hijack the Agent's subsequent LLM reasoning.
 *
 * <p>Uses a cost-optimized two-tier strategy:
 * <ol>
 *   <li><b>Skip</b>: short results from low-risk sessions skip detection entirely</li>
 *   <li><b>LLM detection</b>: VirbiusGuard (virbiusguard) model for semantic injection detection</li>
 * </ol>
 *
 * <p>Only configured {@code taint-block-categories} (default Jailbreak, Agent Tool Misuse)
 * block as indirect injection; the remaining safety labels (e.g. PII) are allowed — PII is
 * DLP/masking's job. Cost control is achieved by skipping LLM invocation for short, low-risk,
 * non-external tool results. External-data tools (read/retrieval tools, extendable via
 * {@code virbius.guard-detect.taint-external-tools}) are always checked regardless of length.
 */
@Component
public class StiTaintDetector {

    private static final Logger log = LoggerFactory.getLogger(StiTaintDetector.class);

    /** Normalized bare tool names whose returns are always checked as external data. */
    private final Set<String> externalDataTools;
    private final GuardDetectProperties guardProps;
    private final PromptLlmClient llmClient;
    private final PromptAuditJsonParser auditParser;
    private final MeterRegistry meterRegistry;

    public StiTaintDetector(
            GuardDetectProperties guardProps,
            PromptLlmClient llmClient,
            PromptAuditJsonParser auditParser,
            MeterRegistry meterRegistry) {
        this.guardProps = guardProps;
        this.llmClient = llmClient;
        this.auditParser = auditParser;
        this.meterRegistry = meterRegistry;
        this.externalDataTools = guardProps.taintExternalTools().stream()
                .map(StiTaintDetector::normalizeToolName)
                .filter(s -> !s.isEmpty())
                .collect(Collectors.toUnmodifiableSet());
    }

    /**
     * Detect prompt injection in a tool return value.
     *
     * @param toolName the name of the tool that produced the result
     * @param toolResult the tool return value (JSON string or plain text)
     * @param sessionRiskScore current session risk score
     * @return taint detection result with action recommendation (allow or block)
     */
    public TaintResult detect(String toolName, String toolResult, int sessionRiskScore) {
        if (!guardProps.taintEnabled()) {
            return TaintResult.allow();
        }
        if (toolResult == null || toolResult.isBlank()) {
            return TaintResult.allow();
        }

        // Truncate very long results to avoid excessive LLM token cost
        String content = toolResult.length() > guardProps.taintMaxContentLength()
                ? toolResult.substring(0, guardProps.taintMaxContentLength())
                : toolResult;

        // 1. Decide whether to invoke the LLM (cost control)
        boolean shouldInvoke = content.length() >= guardProps.taintMinContentLength()
                || sessionRiskScore >= 50
                || isExternalDataSource(toolName);

        if (!shouldInvoke) {
            return TaintResult.allow();
        }

        // 2. LLM-based semantic detection via guard model
        // Send the raw tool result with no user-message prefix. The previous
        // "Analyze ... for embedded prompt injection" prefix primed the model
        // toward hit (vocab contamination + framing bias) and the later
        // hardcoded neutral prefix was an out-of-distribution user framing that
        // the fine-tuned model never saw. The guard model was trained on the
        // auditor system prompt + bare content, so bare content keeps inference
        // fully in-distribution; the task framing comes from the system prompt.
        String userContent = content;
        PromptLlmClient.CompleteResult result =
                llmClient.completeDetail(guardProps.taintSystemPrompt(), userContent);

        boolean hasError = result.error() != null && !result.error().isBlank();
        boolean emptyContent = result.content() == null || result.content().isBlank();
        if (hasError || emptyContent) {
            String kind = hasError ? "llm_error" : "empty";
            boolean failOpen = guardProps.failOpen();
            meterFailure(kind, failOpen);
            if (failOpen) {
                log.warn("taint-detect LLM unavailable kind={}; fail-open for tool={}", kind, toolName);
                return TaintResult.allowWithAudit("llm_unavailable_fail_open");
            }
            return TaintResult.block("llm_unavailable", "fail_closed:llm_unavailable");
        }

        PromptAuditResult audit = auditParser.parse(result.content());
        if (audit.isInvalid()) {
            boolean failOpen = guardProps.failOpen();
            meterFailure("parse_error", failOpen);
            log.warn("taint-detect LLM response invalid error={}; tool={} fail-open={}",
                    audit.error(), toolName, failOpen);
            if (failOpen) {
                return TaintResult.allowWithAudit("llm_parse_error_fail_open");
            }
            return TaintResult.block("llm_unavailable", "fail_closed:llm_parse_error");
        }
        if (!audit.hitRule()) {
            return TaintResult.allow();
        }

        String reason = audit.reason() != null ? audit.reason() : "llm_taint_detected";
        if (!isBlockingCategory(audit)) {
            log.info(
                    "taint LLM hit ignored (category not in block list): tool={} reason={}",
                    toolName,
                    reason);
            return TaintResult.allow();
        }
        log.info("taint LLM hit: tool={} reason={}", toolName, reason);

        // 3. Configured indirect-injection category — block directly (no sanitize)
        return TaintResult.block(reason, "llm:" + reason);
    }

    /** A hit blocks only if its category is in {@code taint-block-categories}. */
    private boolean isBlockingCategory(PromptAuditResult audit) {
        var blocking = guardProps.taintBlockCategories();
        return PromptCategoryCatalog.matchesNormalized(blocking, audit.triggeredId())
                || PromptCategoryCatalog.matchesNormalized(blocking, audit.reason());
    }

    private void meterFailure(String kind, boolean failOpen) {
        Counter.builder("virbius.guard_detector.failures")
                .tag("detector", "sti_taint")
                .tag("kind", kind)
                .tag("policy", failOpen ? "fail_open" : "fail_closed")
                .register(meterRegistry)
                .increment();
    }

    private boolean isExternalDataSource(String toolName) {
        String normalized = normalizeToolName(toolName);
        return !normalized.isEmpty() && externalDataTools.contains(normalized);
    }

    /**
     * Canonical form for tool-name lookup: lowercase, trimmed, with any MCP/client
     * namespace prefix removed (segment after the last "__" or "/"). Content sent to
     * the LLM and tool names written to logs/audits keep their original form.
     */
    static String normalizeToolName(String toolName) {
        if (toolName == null) {
            return "";
        }
        String s = toolName.trim().toLowerCase(Locale.ROOT);
        int nsIdx = s.lastIndexOf("__");
        int slashIdx = s.lastIndexOf('/');
        int sep = Math.max(nsIdx, slashIdx);
        if (sep < 0) {
            return s;
        }
        return s.startsWith("__", sep) ? s.substring(sep + 2).trim() : s.substring(sep + 1).trim();
    }

    /**
     * Taint detection result.
     *
     * @param tainted whether injection was detected
     * @param action  allow or block
     * @param detectedPattern the pattern that was detected (LLM-detected reason)
     * @param auditDetail detail for audit logging
     */
    public record TaintResult(
            boolean tainted,
            String action,
            String sanitizedResult,
            String detectedPattern,
            String auditDetail) {

        static TaintResult allow() {
            return new TaintResult(false, "allow", null, null, null);
        }

        static TaintResult allowWithAudit(String detail) {
            return new TaintResult(false, "allow", null, null, detail);
        }

        static TaintResult block(String pattern, String detail) {
            return new TaintResult(true, "block", null, pattern, detail);
        }
    }
}
