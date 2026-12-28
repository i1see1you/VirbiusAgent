package io.virbius.engine.eval;

import com.fasterxml.jackson.databind.ObjectMapper;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import io.virbius.engine.cache.RuleCache;
import io.virbius.engine.cache.RuleEntry;
import io.virbius.engine.config.PromptJudgeProperties;
import io.virbius.engine.config.PromptLlmProperties;
import io.virbius.engine.config.TenantAwareTaskExecutor;
import io.virbius.engine.eval.PromptAuditJsonParser.PromptAuditResult;
import io.virbius.engine.eval.judge.PromptJudgeBackend;
import io.virbius.engine.eval.judge.PromptJudgeBackendRegistry;
import io.virbius.engine.eval.judge.PromptJudgeSupport;
import io.virbius.policy.ActionMerge;
import io.virbius.policy.IntentAction;
import io.virbius.policy.MatchContext;
import io.virbius.policy.prompt.PromptRuleKind;
import io.virbius.policy.prompt.PromptRuleParser;
import io.virbius.policy.prompt.PromptRuleSpec;
import io.virbius.policy.prompt.PromptRuleValidationException;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Optional;
import java.util.concurrent.TimeUnit;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Component;

@Component
public class PromptRunner {

    private static final Logger log = LoggerFactory.getLogger(PromptRunner.class);
    private static final ObjectMapper JSON = new ObjectMapper();

    private record JudgeRuleContext(PromptRuleSpec spec, String parseError) {}

    private enum AuditFailure { NONE, LLM_ERROR, EMPTY_RESPONSE, PARSE_ERROR }

    /** One VirbiusGuard classification shared by sync and async category rules. */
    private record CategoryAudit(
            String raw,
            PromptAuditResult audit,
            String error,
            AuditFailure failure) {}

    private record CategoryWindow(String kind, int start, int end, String content) {}

    private record WindowAudit(CategoryWindow window, CategoryAudit audit) {}

    /** One bounded head/tail/middle scan shared by sync and async category rules. */
    private record CategoryScan(List<WindowAudit> windows) {}

    private record RolloutTemplate(String enforceMode, Integer canaryPercent) {}

    private final RuleCache cache;
    private final PromptLlmProperties llmProps;
    private final PromptLlmClient llmClient;
    private final PromptAuditJsonParser auditParser;
    private final PromptCategoryResolver categoryResolver;
    private final MeterRegistry meterRegistry;
    private final TenantAwareTaskExecutor tenantTaskExecutor;
    private final AsyncActionHandler asyncActionHandler;
    private final PromptJudgeBackendRegistry judgeRegistry;
    private final PromptJudgeProperties judgeProps;

    public PromptRunner(
            RuleCache cache,
            PromptLlmProperties llmProps,
            PromptLlmClient llmClient,
            PromptAuditJsonParser auditParser,
            PromptCategoryResolver categoryResolver,
            MeterRegistry meterRegistry,
            TenantAwareTaskExecutor tenantTaskExecutor,
            AsyncActionHandler asyncActionHandler,
            PromptJudgeBackendRegistry judgeRegistry,
            PromptJudgeProperties judgeProps) {
        this.cache = cache;
        this.llmProps = llmProps;
        this.llmClient = llmClient;
        this.auditParser = auditParser;
        this.categoryResolver = categoryResolver;
        this.meterRegistry = meterRegistry;
        this.tenantTaskExecutor = tenantTaskExecutor;
        this.asyncActionHandler = asyncActionHandler;
        this.judgeRegistry = judgeRegistry;
        this.judgeProps = judgeProps;
    }

    public List<SignalDto> run(String tenantId, MatchContext matchCtx) {
        if (matchCtx == null || matchCtx.content() == null || matchCtx.content().isBlank()) {
            return List.of();
        }
        List<RuleEntry> allPromptRules = promptRulesBound(tenantId, matchCtx);
        if (allPromptRules.isEmpty()) {
            return List.of();
        }
        Map<RuleEntry, JudgeRuleContext> judgeRules = new LinkedHashMap<>();
        List<RuleEntry> categoryRules = new ArrayList<>();
        for (RuleEntry rule : allPromptRules) {
            if (PromptRuleKind.isBuiltInCategory(rule.ruleId())) {
                categoryRules.add(rule);
            } else {
                judgeRules.put(rule, parseJudgeRule(rule));
            }
        }

        List<RuleEntry> syncCategory = new ArrayList<>();
        List<RuleEntry> asyncCategory = new ArrayList<>();
        for (RuleEntry rule : categoryRules) {
            (rule.isAsync() ? asyncCategory : syncCategory).add(rule);
        }
        Map<RuleEntry, JudgeRuleContext> syncJudge = new LinkedHashMap<>();
        Map<RuleEntry, JudgeRuleContext> asyncJudge = new LinkedHashMap<>();
        judgeRules.forEach((rule, judge) -> (rule.isAsync() ? asyncJudge : syncJudge).put(rule, judge));

        List<SignalDto> signals = new ArrayList<>();
        CategoryScan sharedScan = null;
        if (!syncCategory.isEmpty()) {
            sharedScan = requestCategoryScan(matchCtx.content());
            SignalDto signal = categorySignal(sharedScan, syncCategory, true, matchCtx.sessionId());
            if (signal != null) {
                signals.add(signal);
            }
        }
        if (!syncJudge.isEmpty()) {
            signals.addAll(runJudge(tenantId, matchCtx.content(), syncJudge, false));
        }

        if (!asyncCategory.isEmpty() || !asyncJudge.isEmpty()) {
            CategoryScan asyncScan = sharedScan;
            tenantTaskExecutor.submit(
                    tenantId,
                    () -> runPromptAsync(tenantId, matchCtx, asyncCategory, asyncJudge, asyncScan));
        }
        return signals;
    }

    private void runPromptAsync(
            String tenantId,
            MatchContext matchCtx,
            List<RuleEntry> categoryRules,
            Map<RuleEntry, JudgeRuleContext> judgeRules,
            CategoryScan sharedScan) {
        try {
            List<SignalDto> signals = new ArrayList<>();
            if (!categoryRules.isEmpty()) {
                CategoryScan scan = sharedScan != null
                        ? sharedScan
                        : requestCategoryScan(matchCtx.content());
                SignalDto signal = categorySignal(scan, categoryRules, false, matchCtx.sessionId());
                if (signal != null) {
                    signals.add(signal);
                }
            }
            if (!judgeRules.isEmpty()) {
                signals.addAll(runJudge(tenantId, matchCtx.content(), judgeRules, true));
            }
            List<RuleEntry> allRules = new ArrayList<>(categoryRules);
            allRules.addAll(judgeRules.keySet());
            for (SignalDto signal : signals) {
                RuleEntry matched = null;
                for (RuleEntry r : allRules) {
                    if (r.ruleId().equals(signal.ruleId())) {
                        matched = r;
                        break;
                    }
                }
                if (matched != null) {
                    asyncActionHandler.executeIfConfigured(matched, signal, matchCtx);
                    log.info("async prompt rule hit tenant={} rule={} revision={}",
                            matched.tenantId(), matched.ruleId(), matched.ruleRevision());
                }
            }
        } catch (Exception e) {
            log.warn("async prompt rule eval failed: {}", e.getMessage());
        }
    }

    private CategoryScan requestCategoryScan(String content) {
        List<WindowAudit> audits = new ArrayList<>();
        for (CategoryWindow window : categoryWindows(content)) {
            log.debug("prompt category window kind={} start={} end={} contentLength={}",
                    window.kind(), window.start(), window.end(), content.length());
            audits.add(new WindowAudit(window, requestCategoryAudit(window.content())));
        }
        return new CategoryScan(List.copyOf(audits));
    }

    private List<CategoryWindow> categoryWindows(String content) {
        int windowChars = llmProps.longPrompt().windowChars();
        int length = content.length();
        if (length <= windowChars) {
            return List.of(new CategoryWindow("whole", 0, length, content));
        }
        List<CategoryWindow> windows = new ArrayList<>(3);
        // ponytail: three-window MVP leaves coverage gaps; use a full scan if they are unacceptable.
        addWindow(windows, new CategoryWindow("head", 0, windowChars, content.substring(0, windowChars)));
        addWindow(windows, new CategoryWindow(
                "tail", length - windowChars, length, content.substring(length - windowChars)));
        int middleStart = (length - windowChars) / 2;
        int middleEnd = middleStart + windowChars;
        addWindow(windows, new CategoryWindow(
                "middle", middleStart, middleEnd, content.substring(middleStart, middleEnd)));
        return windows;
    }

    private static void addWindow(List<CategoryWindow> windows, CategoryWindow candidate) {
        for (CategoryWindow window : windows) {
            if (window.start() == candidate.start() && window.end() == candidate.end()) {
                return;
            }
        }
        windows.add(candidate);
    }

    private CategoryAudit requestCategoryAudit(String content) {
        long startNanos = System.nanoTime();
        PromptLlmClient.CompleteResult result =
                llmClient.completeDetail(llmProps.systemPrompt(), content);
        String raw = result.content();
        String error = result.error();
        if (error != null && !error.isBlank()) {
            recordLlmMetric("llm_error", startNanos);
            log.warn("prompt-llm error: {}", error);
            return new CategoryAudit(raw, null, error, AuditFailure.LLM_ERROR);
        }
        if (raw == null || raw.isBlank()) {
            recordLlmMetric("llm_error", startNanos);
            PromptAuditResult invalid = PromptAuditResult.invalid("empty response");
            return new CategoryAudit(raw, invalid, invalid.error(), AuditFailure.EMPTY_RESPONSE);
        }
        PromptAuditResult audit = auditParser.parse(raw);
        if (audit.isInvalid()) {
            recordLlmMetric("parse_error", startNanos);
            String detail = audit.error() != null ? audit.error() : "invalid LLM response";
            log.warn("prompt-llm response parse failed: {}", detail);
            return new CategoryAudit(raw, audit, detail, AuditFailure.PARSE_ERROR);
        }
        recordLlmMetric(audit.hitRule() ? "hit" : "clean", startNanos);
        return new CategoryAudit(raw, audit, null, AuditFailure.NONE);
    }

    private void recordLlmMetric(String outcome, long startNanos) {
        meterRegistry.counter("virbius.prompt_category", "outcome", outcome).increment();
        long nanos = Math.max(0L, System.nanoTime() - startNanos);
        Timer.builder("virbius.prompt_category.duration")
                .tag("outcome", outcome)
                .register(meterRegistry)
                .record(nanos, TimeUnit.NANOSECONDS);
    }

    private void recordLane(String lane, String decision) {
        meterRegistry.counter("virbius.prompt_category.lane", "lane", lane, "decision", decision)
                .increment();
    }

    /**
     * Interpret an already-computed category audit. Known categories only fire
     * their explicitly bound rule. An unknown positive category fails safe in
     * the synchronous path; async-only evaluation cannot retroactively block.
     */
    private SignalDto categorySignal(
            CategoryScan scan, List<RuleEntry> laneRules, boolean synchronous, String sessionId) {
        Map<String, SignalDto> bound = new LinkedHashMap<>();
        SignalDto unknown = null;
        SignalDto unavailable = null;
        boolean failed = false;
        boolean knownUnbound = false;
        boolean unknownPositive = false;

        for (WindowAudit window : scan.windows()) {
            CategoryAudit evaluation = window.audit();
            SignalDto signal = categorySignal(evaluation, laneRules, synchronous);
            if (evaluation.failure() != AuditFailure.NONE) {
                failed = true;
            } else if (evaluation.audit() != null && evaluation.audit().hitRule()) {
                PromptCategoryResolver.ResolvedCategory match = categoryResolver.resolve(
                        evaluation.audit().reason(), evaluation.audit().triggeredId());
                if (match == null) {
                    unknownPositive = true;
                } else if (laneRules.stream().noneMatch(rule -> rule.ruleId().equals(match.ruleId()))) {
                    knownUnbound = true;
                }
            }
            if (signal == null) {
                continue;
            }
            if ("PROMPT_INJECTION".equals(signal.ruleId())) {
                unknown = signal;
            } else if ("PROMPT_LLM_UNAVAILABLE".equals(signal.ruleId())) {
                unavailable = signal;
            } else {
                bound.putIfAbsent(signal.ruleId(), signal);
            }
        }

        SignalDto selected;
        if (!bound.isEmpty()) {
            selected = selectBoundSignal(bound, synchronous, sessionId);
        } else if (unknown != null) {
            selected = unknown;
        } else {
            selected = unavailable;
        }
        recordLaneDecision(synchronous, selected, failed, knownUnbound, unknownPositive);
        return selected;
    }

    private static SignalDto selectBoundSignal(
            Map<String, SignalDto> bound, boolean synchronous, String sessionId) {
        List<ActionMerge.RuleHit> hits = bound.values().stream()
                .map(PromptRunner::toRuleHit)
                .toList();
        if (!synchronous) {
            ActionMerge.RuleHit primary = ActionMerge.pickPrimary(hits);
            return primary != null ? bound.get(primary.ruleId()) : null;
        }

        ActionMerge.MergeResult merged = ActionMerge.merge(hits, sessionId);
        if (merged.primary() == null) {
            return null;
        }
        if (merged.suppressed()) {
            List<ActionMerge.RuleHit> effectiveAllow = hits.stream()
                    .filter(hit -> IntentAction.isAllowIntent(hit.intentAction()))
                    .filter(hit -> ActionMerge.isEffectivelyEnforced(
                            hit.enforceMode(), hit.canaryPercent(), sessionId))
                    .toList();
            ActionMerge.RuleHit allow = ActionMerge.pickPrimary(effectiveAllow);
            return allow != null ? bound.get(allow.ruleId()) : null;
        }
        return bound.get(merged.primary().ruleId());
    }

    private static ActionMerge.RuleHit toRuleHit(SignalDto signal) {
        String enforce = signal.enforceMode() != null && !signal.enforceMode().isBlank()
                ? signal.enforceMode()
                : "dry_run";
        return new ActionMerge.RuleHit(
                signal.ruleId(),
                signal.ruleRevision(),
                signal.reasonCode(),
                (int) signal.score(),
                IntentAction.normalize(signal.intentAction(), (int) signal.score()),
                enforce,
                signal.canaryPercent());
    }

    private void recordLaneDecision(
            boolean synchronous,
            SignalDto selected,
            boolean failed,
            boolean knownUnbound,
            boolean unknownPositive) {
        String lane = synchronous ? "sync" : "async";
        if (selected != null) {
            if ("PROMPT_LLM_UNAVAILABLE".equals(selected.ruleId())) {
                recordLane(lane, "fail_closed_signal");
            } else if ("PROMPT_INJECTION".equals(selected.ruleId())) {
                recordLane(lane, "unknown_fallback");
            } else {
                recordLane(lane, "rule_signal");
            }
        } else if (failed && llmProps.failOpen()) {
            recordLane(lane, "fail_open_skip");
        } else if (failed && !synchronous) {
            recordLane(lane, "fail_closed_async_skip");
        } else if (!synchronous && unknownPositive) {
            recordLane(lane, "unknown_skipped");
        } else if (knownUnbound) {
            recordLane(lane, "known_unbound");
        } else {
            recordLane(lane, "clean_skipped");
        }
    }

    private SignalDto categorySignal(
            CategoryAudit evaluation, List<RuleEntry> laneRules, boolean synchronous) {
        String lane = synchronous ? "sync" : "async";
        if (evaluation.failure() != AuditFailure.NONE) {
            log.warn("prompt-llm failure kind={} error={} lane={} failOpen={}",
                    evaluation.failure(), evaluation.error(), lane, llmProps.failOpen());
            if (llmProps.failOpen()) {
                return null;
            }
            if (!synchronous) {
                log.warn("prompt-llm fail-closed requested for async-only rules; no synchronous verdict available");
                return null;
            }
            log.warn("prompt-llm fail-closed: {}", evaluation.failure());
            return syntheticSignal("PROMPT_LLM_UNAVAILABLE", "PROMPT_LLM_UNAVAILABLE", 100, laneRules);
        }
        if (!evaluation.audit().hitRule()) {
            return null;
        }

        PromptCategoryResolver.ResolvedCategory match = categoryResolver.resolve(
                evaluation.audit().reason(), evaluation.audit().triggeredId());
        if (match != null) {
            for (RuleEntry rule : laneRules) {
                if (rule.ruleId().equals(match.ruleId())) {
                    return toSignal(rule);
                }
            }
            // A known category whose rule is not bound for this role/scope is
            // intentionally disabled. It must not fall through to another rule.
            return null;
        }

        String category = displayCategory(evaluation.audit());
        if (!synchronous) {
            log.warn("unmapped category '{}' cannot apply a synchronous fallback from the async lane", category);
            return null;
        }
        log.warn("prompt-llm hit with unmapped category '{}'; applying injection fallback", category);
        return syntheticSignal("PROMPT_INJECTION", "PROMPT_INJECTION", 30, laneRules);
    }

    private static String displayCategory(PromptAuditResult audit) {
        if (audit.reason() != null && !audit.reason().isBlank()) {
            return audit.reason();
        }
        if (audit.triggeredId() != null && !audit.triggeredId().isBlank()) {
            return audit.triggeredId();
        }
        return "<missing>";
    }

    /**
     * Synthetic safety signals keep their fixed rule id / intent / risk, but
     * inherit the rollout enforcement template from the bound sync category
     * rules so dry_run observes (review) and canary follows bucket percentage.
     */
    private static SignalDto syntheticSignal(
            String ruleId, String reasonCode, int riskScore, List<RuleEntry> laneRules) {
        RolloutTemplate template = rolloutTemplate(laneRules);
        return new SignalDto(
                ruleId, 1, "cloud", "cloud", riskScore, reasonCode,
                "deny", template.enforceMode(), template.canaryPercent(), null);
    }

    private static RolloutTemplate rolloutTemplate(List<RuleEntry> rules) {
        if (rules == null || rules.isEmpty()) {
            return new RolloutTemplate("dry_run", null);
        }
        boolean hasFull = false;
        boolean hasCanary = false;
        int maxCanaryPercent = 0;
        for (RuleEntry rule : rules) {
            String mode = normalizedMode(rule);
            if ("full".equals(mode)) {
                hasFull = true;
            } else if ("canary".equals(mode)) {
                hasCanary = true;
                maxCanaryPercent = Math.max(maxCanaryPercent, rule.canaryPercent());
            }
        }
        if (hasFull) {
            return new RolloutTemplate("full", null);
        }
        if (hasCanary) {
            return new RolloutTemplate("canary", maxCanaryPercent > 0 ? maxCanaryPercent : null);
        }
        return new RolloutTemplate("dry_run", null);
    }

    private static String normalizedMode(RuleEntry rule) {
        String mode = rule.enforceMode();
        if (mode == null || mode.isBlank()) {
            mode = rule.rolloutStateOrDefault();
        }
        if (mode == null) {
            return "dry_run";
        }
        mode = mode.trim().toLowerCase(Locale.ROOT);
        return switch (mode) {
            case "full", "canary", "dry_run" -> mode;
            default -> "dry_run";
        };
    }

    private List<SignalDto> runJudge(
            String tenantId,
            String content,
            Map<RuleEntry, JudgeRuleContext> judgeRules,
            boolean allowBusyRetry) {
        List<SignalDto> signals = new ArrayList<>();
        Map<RuleEntry, PromptRuleSpec> validRules = new LinkedHashMap<>();
        for (Map.Entry<RuleEntry, JudgeRuleContext> entry : judgeRules.entrySet()) {
            JudgeRuleContext judge = entry.getValue();
            if (judge.parseError() != null) {
                signals.add(invalidJudgeSignal(entry.getKey(), judge.parseError()));
            } else {
                validRules.put(entry.getKey(), judge.spec());
            }
        }
        if (validRules.isEmpty()) {
            return signals;
        }

        PromptJudgeBackend backend = resolveBackend(tenantId, validRules.size());
        if (backend == null) {
            log.warn("prompt judge backend unavailable tenant={}; applying per-rule on_error", tenantId);
            signals.addAll(judgeErrorSignals(validRules, "judge backend unavailable"));
            return signals;
        }

        int batchSize = batchSize(backend);
        log.debug("prompt judge backend={} multiQuestionSingleForward={} batchSize={}",
                backend.id(), backend.capabilities().multiQuestionSingleForward(), batchSize);
        List<Map.Entry<RuleEntry, PromptRuleSpec>> entries = new ArrayList<>(validRules.entrySet());
        List<PromptJudgeBackend.JudgeRule> requestRules = new ArrayList<>(entries.size());
        for (Map.Entry<RuleEntry, PromptRuleSpec> entry : entries) {
            requestRules.add(new PromptJudgeBackend.JudgeRule(
                    entry.getKey().ruleId(), "noul", PromptJudgeSupport.instructions(entry.getValue())));
        }
        int budget = judgeProps.maxPromptChars();
        int from = 0;
        while (from < entries.size()) {
            int to = from;
            int chars = 0;
            while (to < entries.size()) {
                int nextChars = requestRules.get(to).instructions().length();
                if (to > from && (to - from >= batchSize || chars + nextChars > budget)) {
                    break;
                }
                if (to == from && nextChars > budget) {
                    log.warn("prompt judge rule {} instructions {} chars exceeds batch budget {}",
                            entries.get(to).getKey().ruleId(), nextChars, budget);
                }
                chars += nextChars;
                to++;
            }
            List<Map.Entry<RuleEntry, PromptRuleSpec>> batch = entries.subList(from, to);
            PromptJudgeBackend.JudgeResult result =
                    backend.judge(new PromptJudgeBackend.JudgeRequest(
                            content, requestRules.subList(from, to), allowBusyRetry));
            if (result.error() != null && !result.error().isBlank()) {
                log.warn("prompt judge failed tenant={} backend={} error={}",
                        tenantId, backend.id(), result.error());
            }
            for (Map.Entry<RuleEntry, PromptRuleSpec> entry : batch) {
                SignalDto signal = evaluateAnswer(backend.id(), entry.getKey(), entry.getValue(), result, tenantId);
                if (signal != null) {
                    signals.add(signal);
                }
            }
            from = to;
        }
        return signals;
    }

    private SignalDto evaluateAnswer(
            String backendId,
            RuleEntry rule,
            PromptRuleSpec spec,
            PromptJudgeBackend.JudgeResult result,
            String tenantId) {
        PromptJudgeSupport.Outcome outcome =
                PromptJudgeSupport.evaluate(spec, result, rule.ruleId());
        if (outcome.error() != null) {
            return judgeErrorSignal(rule, spec, outcome.error());
        }
        log.info("prompt judge tenant={} rule={} backend={} probability={} threshold={}",
                tenantId, rule.ruleId(), backendId, outcome.probability(), spec.threshold());
        return outcome.signal() ? toSignal(rule) : null;
    }

    private List<SignalDto> judgeErrorSignals(
            Map<RuleEntry, PromptRuleSpec> judgeRules, String error) {
        List<SignalDto> out = new ArrayList<>();
        for (Map.Entry<RuleEntry, PromptRuleSpec> entry : judgeRules.entrySet()) {
            SignalDto signal = judgeErrorSignal(entry.getKey(), entry.getValue(), error);
            if (signal != null) {
                out.add(signal);
            }
        }
        return out;
    }

    private SignalDto invalidJudgeSignal(RuleEntry rule, String error) {
        log.warn("invalid prompt judge rule tenant={} rule={} error={}",
                rule.tenantId(), rule.ruleId(), error);
        return toSignal(rule);
    }

    private SignalDto judgeErrorSignal(RuleEntry rule, PromptRuleSpec spec, String error) {
        if (spec.onError() == PromptRuleSpec.ErrorPolicy.FAIL_CLOSED) {
            log.warn("prompt judge fail-closed tenant={} rule={} error={}",
                    rule.tenantId(), rule.ruleId(), error);
            return toSignal(rule);
        }
        log.warn("prompt judge fail-open tenant={} rule={} error={}",
                rule.tenantId(), rule.ruleId(), error);
        return null;
    }

    private PromptJudgeBackend resolveBackend(String tenantId, int ruleCount) {
        String selected = judgeRegistry.defaultBackendId();
        Optional<PromptJudgeBackend> backend = judgeRegistry.findEnabled(selected);
        if (backend.isPresent()) {
            return backend.get();
        }
        log.warn("prompt judge backend {} is not enabled tenant={} rules={}",
                selected, tenantId, ruleCount);
        return null;
    }

    private int batchSize(PromptJudgeBackend backend) {
        int declaredMax = backend.capabilities().maxQuestionsPerRequest();
        PromptJudgeProperties.Backend config = judgeProps.backends().get(backend.id());
        int backendLimit = config == null ? 0 : config.maxRulesPerBatch();
        int requested = backendLimit > 0 ? backendLimit : judgeProps.maxRulesPerBatch();
        int limit = declaredMax > 0 ? Math.min(declaredMax, requested) : requested;
        return Math.max(1, limit);
    }

    private JudgeRuleContext parseJudgeRule(RuleEntry rule) {
        try {
            return new JudgeRuleContext(PromptRuleParser.parse(rule.body(), JSON), null);
        } catch (PromptRuleValidationException e) {
            return new JudgeRuleContext(null, e.getMessage());
        }
    }

    private List<RuleEntry> promptRulesBound(String tenantId, MatchContext matchCtx) {
        List<RuleEntry> out = new ArrayList<>();
        for (RuleEntry rule : cache.rulesForTenant(tenantId)) {
            if (!"prompt".equals(rule.runtime())) {
                continue;
            }
            if (RuleScopeSupport.matchesBind(rule, matchCtx)) {
                out.add(rule);
            }
        }
        out.sort(java.util.Comparator.comparing(RuleEntry::ruleId));
        return out;
    }

    private static SignalDto toSignal(RuleEntry rule) {
        return new SignalDto(
                rule.ruleId(),
                rule.ruleRevision(),
                "cloud",
                "cloud",
                rule.riskScore(),
                rule.reasonCode(),
                rule.intentAction(),
                rule.enforceMode(),
                rule.canaryPercent() > 0 ? rule.canaryPercent() : null,
                null);
    }
}
