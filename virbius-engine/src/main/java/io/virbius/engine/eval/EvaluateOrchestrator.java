package io.virbius.engine.eval;

import io.virbius.engine.audit.AuditWriter;
import io.virbius.engine.cache.PolicyDataCache;
import io.virbius.engine.cache.RuleCache;
import io.virbius.engine.challenge.ChallengeService;
import io.virbius.engine.config.PromptLlmProperties;
import io.virbius.engine.eval.PromptInjectionDetector.InjectionDetectionResult;
import io.virbius.engine.eval.StiTaintDetector.TaintResult;
import io.virbius.engine.eval.TrustViolationDetector.TrustViolationResult;
import com.fasterxml.jackson.core.type.TypeReference;
import com.fasterxml.jackson.databind.ObjectMapper;
import io.virbius.policy.MatchContext;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Service;

@Service
public class EvaluateOrchestrator {

    private static final Logger log = LoggerFactory.getLogger(EvaluateOrchestrator.class);

    private final ScriptRuleRunner scriptRuleRunner;
    private final PromptRunner promptRunner;
    private final AuditWriter auditWriter;
    private final PolicyMerger policyMerger;
    private final ChallengeService challengeService;
    private final PromptInjectionDetector injectionDetector;
    private final StiTaintDetector taintDetector;
    private final SessionRiskManager sessionRiskManager;
    private final TrustViolationDetector trustViolationDetector;
    private final PolicyDataCache policyDataCache;
    private final RuleCache ruleCache;
    private final PromptLlmProperties promptLlmProperties;
    private final FileGuardService fileGuardService;
    private final ChainPatternDetector chainPatternDetector;
    private final RetryEscapeDetector retryEscapeDetector;
    private final SessionHistoryService sessionHistoryService;
    private final ReviewRiskGuard reviewRiskGuard;

    private final ObjectMapper objectMapper = new ObjectMapper();

    // P2: intent_action weighted risk accumulation
    private final double blockWeight;
    private final double challengeWeight;
    private final double reviewWeight;
    private final double allowWeight;

    public EvaluateOrchestrator(
            ScriptRuleRunner scriptRuleRunner,
            PromptRunner promptRunner,
            AuditWriter auditWriter,
            PolicyMerger policyMerger,
            ChallengeService challengeService,
            PromptInjectionDetector injectionDetector,
            StiTaintDetector taintDetector,
            SessionRiskManager sessionRiskManager,
            TrustViolationDetector trustViolationDetector,
            PolicyDataCache policyDataCache,
            RuleCache ruleCache,
            PromptLlmProperties promptLlmProperties,
            FileGuardService fileGuardService,
            ChainPatternDetector chainPatternDetector,
            RetryEscapeDetector retryEscapeDetector,
            SessionHistoryService sessionHistoryService,
            ReviewRiskGuard reviewRiskGuard,
            @Value("${virbius.session-risk.intent-weight.block:0.5}") double blockWeight,
            @Value("${virbius.session-risk.intent-weight.challenge:0.1}") double challengeWeight,
            @Value("${virbius.session-risk.intent-weight.review:0.0}") double reviewWeight,
            @Value("${virbius.session-risk.intent-weight.allow:0.0}") double allowWeight) {
        this.scriptRuleRunner = scriptRuleRunner;
        this.promptRunner = promptRunner;
        this.auditWriter = auditWriter;
        this.policyMerger = policyMerger;
        this.challengeService = challengeService;
        this.injectionDetector = injectionDetector;
        this.taintDetector = taintDetector;
        this.sessionRiskManager = sessionRiskManager;
        this.trustViolationDetector = trustViolationDetector;
        this.policyDataCache = policyDataCache;
        this.ruleCache = ruleCache;
        this.promptLlmProperties = promptLlmProperties;
        this.fileGuardService = fileGuardService;
        this.chainPatternDetector = chainPatternDetector;
        this.retryEscapeDetector = retryEscapeDetector;
        this.sessionHistoryService = sessionHistoryService;
        this.reviewRiskGuard = reviewRiskGuard;
        this.blockWeight = blockWeight;
        this.challengeWeight = challengeWeight;
        this.reviewWeight = reviewWeight;
        this.allowWeight = allowWeight;
    }

    public EvaluateResponseDto evaluate(EvaluateRequestDto req) {
        // Review-role semantics (see PROTOCOL "evaluate role side-effect matrix";
        // the role enum input|output|tool_call is enforced at the HTTP boundary):
        //   role=input  — content review of a user message; feeds session risk
        //                 (enforced hits only, once per trace) but never creates
        //                 challenges, counters or tool-call history.
        //   role=output — content review of a model answer; ZERO side effects
        //                 (disposal is computed by OutputReviewService).
        //   role=tool_call (also the blank default) — full pipeline behavior.
        String role = req.role() != null ? req.role().trim().toLowerCase(java.util.Locale.ROOT) : "";
        boolean reviewInput = "input".equals(role);
        boolean reviewOutput = "output".equals(role);
        boolean review = reviewInput || reviewOutput;
        // A1: Inject tool_name / tool_session_key as vars for cumulative aggregation
        String toolName = req.toolName() != null ? req.toolName() : "";
        String sessionId = req.sessionId() != null ? req.sessionId() : "";
        Map<String, String> vars = new HashMap<>(req.vars() != null ? req.vars() : Map.of());
        vars.put("tool_name", toolName);
        // A missing role has always meant tool_call at the API boundary. Keep
        // that normalization in rule scope matching as well.
        vars.put("role", role.isEmpty() ? "tool_call" : role);
        // Expose the session user so groovy rules can inspect it via ctx.var('user_id').
        // The caller may pass user_id either explicitly in vars or as the request user_id field.
        if (req.userId() != null && !req.userId().isBlank() && !vars.containsKey("user_id")) {
            vars.put("user_id", req.userId());
        }
        if (!toolName.isEmpty() && !sessionId.isEmpty()) {
            vars.put("tool_session_key", "tool:" + toolName + "-session:" + sessionId);
        }
        // Expose request content as a var so groovy rules can inspect it via ctx.var('content')
        if (req.content() != null && !req.content().isBlank()) {
            vars.put("content", req.content());
        }
        // Expose individual tool call args as vars with "args." prefix to avoid conflicts with system vars.
        // Groovy rules access tool args via ctx.var('args.entity_type'), ctx.var('args.limit'), etc.
        if (req.argsJson() != null && !req.argsJson().isBlank()) {
            try {
                Map<String, Object> parsed = objectMapper.readValue(
                        req.argsJson(), new TypeReference<Map<String, Object>>() {});
                for (Map.Entry<String, Object> e : parsed.entrySet()) {
                    if (e.getValue() != null) {
                        vars.put("args." + e.getKey(), String.valueOf(e.getValue()));
                    }
                }
            } catch (Exception e) {
                // argsJson is caller-provided — parse failures are non-fatal
                log.debug("failed to parse argsJson: {}", e.getMessage());
            }
        }
        List<SignalDto> signals = new ArrayList<>();
        if (req.priorSignals() != null) {
            signals.addAll(req.priorSignals());
        }

        // --- P1.0: Multimodal attachment detection (image/PDF/Word → text → injection).
        // Blacklist match evidence flows on to the rule phase: groovy rules read it
        // via imageMatch(listName) and apply their own thresholds. ---
        Map<String, ImageBlacklistService.BlacklistHit> imageEvidence = Map.of();
        if (req.attachments() != null && !req.attachments().isEmpty()) {
            FileGuardService.FileGuardResult fileGuard =
                    fileGuardService.check(req.tenantId(), req.attachments());
            signals.addAll(fileGuard.signals());
            imageEvidence = fileGuard.imageEvidence();
        }

        // Main content classification is rule-driven through PromptRunner.
        // PromptInjectionDetector remains dedicated to attachment chunks and
        // /v1/memory/check; no hidden second VirbiusGuard call runs here.

        // --- P1.4: Trust Violation Detection (boundary leakage / injection leakage) ---
        // Inspect Agent-generated content for leaked trust boundary tags or
        // injection patterns originating from high/network risk tool results.
        TrustViolationResult trustResult = trustViolationDetector.detect(req.content(), toolName);
        if (trustResult.violated()) {
            log.info("trust violation detected: tenant={} session={} type={} pattern={} riskDelta={}",
                    req.tenantId(), req.sessionId(),
                    trustResult.violationType(), trustResult.matchedPattern(),
                    trustResult.riskDelta());
            signals.add(new SignalDto(
                    "TRUST_VIOLATION",
                    1,
                    "cloud",
                    "cloud",
                    trustResult.riskDelta(),
                    trustResult.matchedPattern(),
                    "warn",
                    "full",
                    null,
                    null));
        }

        MatchContext matchCtx = MatchContext.forToolCallWithRoute(
                req.content(),
                req.userId(),
                req.deviceId(),
                null,
                req.sessionId(),
                vars,
                req.routeUri(),
                req.upstreamId(),
                toolName);

        signals.addAll(promptRunner.run(req.tenantId(), matchCtx));
        ScriptRuleRunner.ScriptRunResult scriptResult =
                scriptRuleRunner.runWithDelta(req.tenantId(), matchCtx, req.priorSignals(), imageEvidence);
        signals.addAll(scriptResult.signals());

        // --- C1/C2: temporal chain + retry-escape detection (session history) ---
        // Behavioural detectors over the tool-call history — review roles carry
        // content, not tool calls, so they are skipped for input/output review.
        if (!review) {
            try {
                String tenant = req.tenantId() != null ? req.tenantId() : "default";
                boolean chainRuleActive = ruleCache.get(tenant, "chain-exfil") != null;
                boolean retryRuleActive = ruleCache.get(tenant, "retry-escape") != null;
                if (!chainRuleActive || !retryRuleActive) {
                    List<Map<String, Object>> history = sessionHistoryService.history(sessionId);
                    if (!chainRuleActive) {
                        signals.addAll(chainPatternDetector.detect(history, toolName, req.argsJson()));
                    }
                    if (!retryRuleActive) {
                        retryEscapeDetector.detect(history, toolName, req.argsJson()).ifPresent(signals::add);
                    }
                }
            } catch (Exception e) {
                log.warn("session-history detection failed: {}", e.getMessage());
            }
        }

        PolicyMerger.PolicyMergeResult merged = policyMerger.merge(req.tenantId(), req.sessionId(), signals);
        EngineDecisionDto decision = merged.decision();
        SignalDto primary = merged.primarySignal();
        boolean degraded = false;

        String primaryRuleId = primary != null ? primary.ruleId() : "POLICY_ALLOW";
        int primaryRevision = primary != null ? primary.ruleRevision() : 0;
        String reasonCode = primary != null ? primary.reasonCode() : "POLICY_ALLOW";

        auditWriter.write(req, decision, primaryRuleId, primaryRevision, reasonCode, degraded);

        // A1: Auto-ingest cumulative counters (configuration-driven, after rule evaluation)
        // A1: Record tool call in session state (for session-level toolCallCount)
        // Both are tool-call side effects — skipped for review roles (an
        // input/output review must not pollute counters or tool history).
        if (!review) {
            try {
                scriptRuleRunner.ingestCumulatives(
                        req.tenantId() != null ? req.tenantId() : "default", matchCtx);
            } catch (Exception e) {
                log.warn("cumulative ingest failed: {}", e.getMessage());
            }

            try {
                scriptRuleRunner.recordToolCall(sessionId, toolName, req.argsJson(),
                        !"block".equalsIgnoreCase(decision.effectiveAction()));
            } catch (Exception e) {
                log.warn("recordToolCall failed: {}", e.getMessage());
            }
        }

        // Compute args hash for challenge binding
        String argsJson = req.argsJson() != null ? req.argsJson() : "";
        String argsHash = ChallengeService.computeArgsHash(toolName, argsJson);

        // Per-tool approval mode from the tool registry (via PolicyDataCache):
        //   strict → exemption bound to session+tool+args_hash (exact args required)
        //   lax    → exemption bound to session+tool (any args, tolerates LLM args jitter)
        String approvalMode = lookupApprovalMode(req.tenantId(), toolName);

        // Check session-level exemption: if this session+tool was previously approved
        // (binding per approval_mode), bypass the challenge and allow the call.
        // This check is done BEFORE risk score update so that exempted calls
        // do not accumulate chain_anomaly risk from the triggering rule.
        // Review roles never participate in the challenge flow.
        String effectiveAction = decision.effectiveAction();
        String challengeId = null;
        boolean exempted = false;
        if (!review) {
            exempted = "challenge".equalsIgnoreCase(effectiveAction)
                    && challengeService.hasActiveExemption(sessionId, toolName, argsHash, approvalMode);
            if (exempted) {
                log.info("challenge bypassed by session exemption: tenant={} session={} tool={} args_hash={} approval_mode={}",
                        req.tenantId(), sessionId, toolName, argsHash, approvalMode);
                effectiveAction = "allow";
            }
        }

        // --- P1.3: Session Risk adaptive scoring (multi-dimensional weighted + time decay) ---
        // When a challenge is bypassed by session exemption, skip chain_anomaly
        // accumulation so that approved retries don't inflate the risk score.
        //
        // Review-role policy:
        //   role=output — read-only (never updates the score);
        //   role=input  — updates only on enforced hits, at most once per trace
        //                 (ReviewRiskGuard dedup); otherwise read-only.
        int sessionRiskScore = 0;
        if (reviewOutput) {
            try {
                sessionRiskScore = sessionRiskManager.getRiskScore(sessionId);
            } catch (Exception e) {
                log.warn("sessionRiskManager.getRiskScore failed: {}", e.getMessage());
            }
        } else {
            try {
                String riskTenant = req.tenantId() != null ? req.tenantId() : "default";
                // PROMPT_INJECTION is now reserved for attachment hits and
                // PromptRunner's unknown-category safety fallback. Ordinary
                // category rules contribute only through signalChainDelta, so
                // one content hit is not charged to two risk dimensions.
                // Only effectively enforced hits (full or in-bucket canary) feed
                // the risk score for every role; dry_run / out-of-bucket canary
                // hits must not inflate production risk.
                int injectionHits = (int) signals.stream()
                        .filter(s -> "PROMPT_INJECTION".equals(s.ruleId()))
                        .filter(s -> s.score() > 0)
                        .filter(s -> policyMerger.isEffectivelyEnforced(riskTenant, s, sessionId))
                        .count();
                int injectionRiskDelta = signals.stream()
                        .filter(s -> "PROMPT_INJECTION".equals(s.ruleId()))
                        .filter(s -> s.score() > 0)
                        .filter(s -> policyMerger.isEffectivelyEnforced(riskTenant, s, sessionId))
                        .mapToInt(s -> (int) Math.round(s.score()))
                        .max()
                        .orElse(15);
                // P2: weight chainDelta by intent_action so that challenge/review
                // don't inflate risk as aggressively as block.
                int signalChainDelta = exempted ? 0 : signals.stream()
                        .filter(s -> s.ruleId() != null
                                && !"PROMPT_INJECTION".equals(s.ruleId())
                                && s.score() > 0)
                        .filter(s -> policyMerger.isEffectivelyEnforced(riskTenant, s, sessionId))
                        .mapToInt(s -> {
                            double weight = switch (s.intentAction() == null ? "allow" : s.intentAction().toLowerCase()) {
                                case "deny", "block" -> blockWeight;
                                case "challenge" -> challengeWeight;
                                case "review" -> reviewWeight;
                                default -> allowWeight;
                            };
                            return (int) Math.round(s.score() * weight);
                        })
                        .sum();
                // Rule-declared chain anomaly (ctx.incrementRiskScore) is fed through the same
                // chain_anomaly dimension; suppressed on challenge exemption like signal deltas.
                int chainDelta = exempted ? 0 : signalChainDelta + scriptResult.chainAnomalyDelta();
                boolean increment = true;
                if (reviewInput) {
                    boolean enforcedHit = injectionHits > 0 || signalChainDelta > 0
                            || scriptResult.chainAnomalyDelta() > 0;
                    increment = enforcedHit && reviewRiskGuard.tryAcquire(req.traceId());
                }
                if (increment) {
                    RiskUpdateInput riskInput = new RiskUpdateInput(
                            sessionId,
                            riskTenant,
                            req.riskQuota() > 0 ? req.riskQuota() : 100, // from License JWT, fallback 100
                            injectionHits,
                            injectionRiskDelta,
                            chainDelta,
                            0); // falco alerts are async, consumed from pending counter
                    sessionRiskScore = sessionRiskManager.updateRiskScore(riskInput);
                } else {
                    sessionRiskScore = sessionRiskManager.getRiskScore(sessionId);
                }
            } catch (Exception e) {
                log.warn("sessionRiskManager.updateRiskScore failed: {}", e.getMessage());
            }
        }

        // If effective_action is still "challenge", create a challenge record in Redis
        // (never for review roles — an input/output review cannot be "approved"
        // through the tool-challenge flow).
        if (!review && "challenge".equalsIgnoreCase(effectiveAction)) {
            challengeId = challengeService.createChallenge(
                    req.tenantId() != null ? req.tenantId() : "default",
                    req.sessionId() != null ? req.sessionId() : "",
                    toolName,
                    argsHash,
                    primaryRuleId,
                    reasonCode,
                    decision.maxRiskScore(),
                    approvalMode);
        }

        return new EvaluateResponseDto(
                effectiveAction,
                decision.maxRiskScore(),
                sessionRiskScore,
                primaryRuleId,
                primaryRevision,
                reasonCode,
                req.traceId(),
                degraded,
                decision.enforceMode(),
                challengeId,
                argsHash);
    }

    /**
     * Look up the tool's challenge approval mode from the policy cache.
     *
     * <p>Unregistered tools (or registries without the field) default to
     * {@code strict} — the safe, args-bound behavior.
     *
     * @param tenantId the request tenant (falls back to "default")
     * @param toolName the tool being called
     * @return {@code strict} or {@code lax}
     */
    private String lookupApprovalMode(String tenantId, String toolName) {
        if (toolName == null || toolName.isBlank()) {
            return ChallengeService.APPROVAL_MODE_STRICT;
        }
        try {
            PolicyDataCache.TenantPolicyData data =
                    policyDataCache.get(tenantId != null && !tenantId.isBlank() ? tenantId : "default");
            if (data == null) {
                return ChallengeService.APPROVAL_MODE_STRICT;
            }
            PolicyDataCache.ToolPolicyEntry entry = data.toolPolicies().get(toolName);
            if (entry != null && ChallengeService.APPROVAL_MODE_LAX.equalsIgnoreCase(
                    entry.approvalMode() != null ? entry.approvalMode().trim() : "")) {
                return ChallengeService.APPROVAL_MODE_LAX;
            }
        } catch (Exception e) {
            log.warn("approval_mode lookup failed for tool={}: {}", toolName, e.getMessage());
        }
        return ChallengeService.APPROVAL_MODE_STRICT;
    }

    /**
     * P1.2: Evaluate a tool return value for STI Taint (prompt injection in tool results).
     *
     * <p>Called by MCP Proxy after a tool completes, before returning the result to the Agent.
     */
    public ToolResultResponseDto evaluateToolResult(ToolResultRequestDto req) {
        TaintResult result = taintDetector.detect(
                req.toolName(),
                req.toolResult(),
                req.sessionRiskScore());

        String action = result.action();
        String reason = result.auditDetail() != null ? result.auditDetail() : action;

        if (result.tainted()) {
            log.info("STI taint detected: tenant={} session={} tool={} action={} pattern={}",
                    req.tenantId(), req.sessionId(), req.toolName(),
                    action, result.detectedPattern());
        }

        return new ToolResultResponseDto(
                action,
                result.detectedPattern(),
                reason,
                req.traceId());
    }

    /**
     * P1.3: LLM-based injection detection for memory writes.
     *
     * <p>Called by MCP Proxy after local Memory Interceptor checks (size, credentials, PII)
     * pass, to perform semantic injection detection on the content being written.
     *
     * <p>Delegates to PromptInjectionDetector for the actual LLM detection.
     */
    public MemoryCheckResponseDto checkMemory(MemoryCheckRequestDto req) {
        InjectionDetectionResult result = injectionDetector.detect(req.getContent());

        if (result.hit()) {
            log.info("memory injection detected: tenant={} session={} tool={} pattern={}",
                    req.getTenantId(), req.getSessionId(), req.getToolName(), result.matchedPattern());
            return MemoryCheckResponseDto.builder()
                    .allowed(false)
                    .blockReason(result.matchedPattern())
                    .riskScore(result.riskDelta())
                    .model(promptLlmProperties.model())
                    .metadata("llm_injection_detected")
                    .build();
        }

        return MemoryCheckResponseDto.builder()
                .allowed(true)
                .blockReason(null)
                .riskScore(0)
                .model(promptLlmProperties.model())
                .metadata(null)
                .build();
    }
}
