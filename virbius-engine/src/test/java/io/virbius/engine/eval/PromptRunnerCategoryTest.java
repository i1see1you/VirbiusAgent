package io.virbius.engine.eval;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.doAnswer;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.times;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

import com.fasterxml.jackson.databind.ObjectMapper;
import io.micrometer.core.instrument.simple.SimpleMeterRegistry;
import io.virbius.engine.cache.RuleCache;
import io.virbius.engine.cache.RuleEntry;
import io.virbius.engine.config.PromptJudgeProperties;
import io.virbius.engine.config.PromptLlmProperties;
import io.virbius.engine.config.TenantAwareTaskExecutor;
import io.virbius.engine.eval.judge.PromptJudgeBackendRegistry;
import io.virbius.policy.ActionMerge;
import io.virbius.policy.MatchContext;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.mockito.ArgumentCaptor;

class PromptRunnerCategoryTest {

    private RuleCache cache;
    private PromptLlmClient llmClient;
    private AsyncActionHandler asyncActions;
    private SimpleMeterRegistry meterRegistry;

    @BeforeEach
    void setUp() {
        cache = mock(RuleCache.class);
        llmClient = mock(PromptLlmClient.class);
        asyncActions = mock(AsyncActionHandler.class);
        meterRegistry = new SimpleMeterRegistry();
    }

    @Test
    void syncAndAsyncCategoriesShareOneAuditAndExecuteActionOnce() {
        RuleEntry sync = categoryRule("prompt-violent", false);
        RuleEntry async = categoryRule("prompt-jailbreak", true);
        when(cache.rulesForTenant("default")).thenReturn(List.of(sync, async));
        when(llmClient.completeDetail(any(), any())).thenReturn(audit("Jailbreak"));

        PromptRunner runner = runner(true, true);
        List<SignalDto> signals = runner.run("default", ctx());

        assertTrue(signals.isEmpty()); // the mapped rule is async
        verify(llmClient, times(1)).completeDetail(any(), any());
        verify(asyncActions, times(1)).executeIfConfigured(any(), any(), any());
    }

    @Test
    void unknownCategoryBlocksSynchronouslyWithoutAnAsyncDuplicate() {
        when(cache.rulesForTenant("default")).thenReturn(List.of(
                categoryRule("prompt-violent", false),
                categoryRule("prompt-jailbreak", true)));
        when(llmClient.completeDetail(any(), any())).thenReturn(audit("FutureCategory"));

        List<SignalDto> signals = runner(true, true).run("default", ctx());

        assertEquals(1, signals.size());
        assertEquals("PROMPT_INJECTION", signals.get(0).ruleId());
        assertEquals("deny", signals.get(0).intentAction());
        assertEquals("full", signals.get(0).enforceMode());
        verify(llmClient, times(1)).completeDetail(any(), any());
        verify(asyncActions, never()).executeIfConfigured(any(), any(), any());
    }

    @Test
    void unknownCategoryInheritsDryRunAndReviewsThroughPolicyMerger() {
        when(cache.rulesForTenant("default"))
                .thenReturn(List.of(categoryRule("prompt-violent", false, "dry_run", 0, Map.of("bind_scope", "global"))));
        when(llmClient.completeDetail(any(), any())).thenReturn(audit("FutureCategory"));

        List<SignalDto> signals = runner(true, false).run("default", ctx());

        assertEquals(1, signals.size());
        SignalDto signal = signals.get(0);
        assertEquals("PROMPT_INJECTION", signal.ruleId());
        assertEquals("deny", signal.intentAction());
        assertEquals(30, signal.score());
        assertEquals("dry_run", signal.enforceMode());
        assertNull(signal.canaryPercent());

        PolicyMerger merger = new PolicyMerger(cache);
        assertEquals(
                "review",
                merger.merge("default", "sess", signals).decision().effectiveAction());
    }

    @Test
    void unknownCategoryInheritsCanaryMaxPercentAndBucketDecision() {
        when(cache.rulesForTenant("default")).thenReturn(List.of(
                categoryRule("prompt-violent", false, "canary", 10, Map.of("bind_scope", "global")),
                categoryRule("prompt-jailbreak", false, "canary", 30, Map.of("bind_scope", "global"))));
        when(llmClient.completeDetail(any(), any())).thenReturn(audit("FutureCategory"));

        List<SignalDto> signals = runner(true, false).run("default", ctx());

        assertEquals(1, signals.size());
        SignalDto signal = signals.get(0);
        assertEquals("PROMPT_INJECTION", signal.ruleId());
        assertEquals("canary", signal.enforceMode());
        assertEquals(30, signal.canaryPercent());

        PolicyMerger merger = new PolicyMerger(cache);
        String inBucket = sessionFor(30, true);
        String outBucket = sessionFor(30, false);
        assertEquals(
                "block",
                merger.merge("default", inBucket, signals).decision().effectiveAction());
        assertEquals(
                "review",
                merger.merge("default", outBucket, signals).decision().effectiveAction());
        assertEquals(
                "review",
                merger.merge("default", "", signals).decision().effectiveAction());
    }

    @Test
    void mixedRolloutTemplatesPreferFullThenMaxCanary() {
        when(cache.rulesForTenant("default")).thenReturn(List.of(
                categoryRule("prompt-violent", false, "dry_run", 0, Map.of("bind_scope", "global")),
                categoryRule("prompt-jailbreak", false, "canary", 20, Map.of("bind_scope", "global"))));
        when(llmClient.completeDetail(any(), any())).thenReturn(audit("FutureCategory"));

        SignalDto canary = runner(true, false).run("default", ctx()).get(0);
        assertEquals("canary", canary.enforceMode());
        assertEquals(20, canary.canaryPercent());

        when(cache.rulesForTenant("default")).thenReturn(List.of(
                categoryRule("prompt-violent", false, "canary", 20, Map.of("bind_scope", "global")),
                categoryRule("prompt-jailbreak", false, "full", 0, Map.of("bind_scope", "global"))));

        SignalDto full = runner(true, false).run("default", ctx()).get(0);
        assertEquals("full", full.enforceMode());
        assertNull(full.canaryPercent());
    }

    @Test
    void asyncOnlyUnknownCategoryCannotRetroactivelyBlock() {
        when(cache.rulesForTenant("default"))
                .thenReturn(List.of(categoryRule("prompt-jailbreak", true)));
        when(llmClient.completeDetail(any(), any())).thenReturn(audit("FutureCategory"));

        List<SignalDto> signals = runner(true, true).run("default", ctx());

        assertTrue(signals.isEmpty());
        verify(llmClient, times(1)).completeDetail(any(), any());
        verify(asyncActions, never()).executeIfConfigured(any(), any(), any());
    }

    @Test
    void failClosedUsesDeterministicUnavailableSignal() {
        when(cache.rulesForTenant("default"))
                .thenReturn(List.of(categoryRule("prompt-jailbreak", false)));
        when(llmClient.completeDetail(any(), any()))
                .thenReturn(new PromptLlmClient.CompleteResult("", "connection refused"));

        List<SignalDto> signals = runner(false, false).run("default", ctx());

        assertEquals(1, signals.size());
        assertEquals("PROMPT_LLM_UNAVAILABLE", signals.get(0).ruleId());
        assertEquals("PROMPT_LLM_UNAVAILABLE", signals.get(0).reasonCode());
        assertEquals("deny", signals.get(0).intentAction());
        assertEquals("full", signals.get(0).enforceMode());
    }

    @Test
    void failClosedInheritsDryRunTemplateAndCountsOneLlmMetric() {
        when(cache.rulesForTenant("default"))
                .thenReturn(List.of(categoryRule("prompt-jailbreak", false, "dry_run", 0, Map.of("bind_scope", "global"))));
        when(llmClient.completeDetail(any(), any()))
                .thenReturn(new PromptLlmClient.CompleteResult("", "connection refused"));

        List<SignalDto> signals = runner(false, false).run("default", ctx());

        assertEquals(1, signals.size());
        assertEquals("PROMPT_LLM_UNAVAILABLE", signals.get(0).ruleId());
        assertEquals("dry_run", signals.get(0).enforceMode());
        PolicyMerger merger = new PolicyMerger(cache);
        assertEquals(
                "review",
                merger.merge("default", "sess", signals).decision().effectiveAction());
        assertEquals(
                1.0,
                meterRegistry.get("virbius.prompt_category")
                        .tag("outcome", "llm_error")
                        .counter()
                        .count());
    }

    @Test
    void failOpenReturnsNoSignalOnLlmFailure() {
        when(cache.rulesForTenant("default"))
                .thenReturn(List.of(categoryRule("prompt-jailbreak", false)));
        when(llmClient.completeDetail(any(), any()))
                .thenReturn(new PromptLlmClient.CompleteResult("", "connection refused"));

        assertTrue(runner(true, false).run("default", ctx()).isEmpty());
    }

    @Test
    void malformedNonBlankResponsesFailClosedAndCountParseErrors() {
        when(cache.rulesForTenant("default"))
                .thenReturn(List.of(categoryRule("prompt-jailbreak", false)));
        List<String> garbage = List.of(
                "some random text",
                "<html><body>502 Bad Gateway</body></html>",
                "{\"foo\": 1}",
                "{\"hit_rule\": \"maybe\"}");
        for (String raw : garbage) {
            when(llmClient.completeDetail(any(), any()))
                    .thenReturn(new PromptLlmClient.CompleteResult(raw, null));
            List<SignalDto> signals = runner(false, false).run("default", ctx());
            assertEquals(1, signals.size(), "expected fail-closed signal for: " + raw);
            assertEquals("PROMPT_LLM_UNAVAILABLE", signals.get(0).ruleId());
            assertEquals(100, signals.get(0).score());
            assertEquals("full", signals.get(0).enforceMode());
        }
        assertEquals(
                4.0,
                meterRegistry.get("virbius.prompt_category")
                        .tag("outcome", "parse_error")
                        .counter()
                        .count());
    }

    @Test
    void malformedNonBlankResponsesFailOpenWithNoSignal() {
        when(cache.rulesForTenant("default"))
                .thenReturn(List.of(categoryRule("prompt-jailbreak", false)));
        when(llmClient.completeDetail(any(), any()))
                .thenReturn(new PromptLlmClient.CompleteResult("some random text", null));

        assertTrue(runner(true, false).run("default", ctx()).isEmpty());
        assertEquals(
                1.0,
                meterRegistry.get("virbius.prompt_category")
                        .tag("outcome", "parse_error")
                        .counter()
                        .count());
    }

    @Test
    void positiveHitWithoutCategoryStillUsesUnknownFallback() {
        when(cache.rulesForTenant("default"))
                .thenReturn(List.of(categoryRule("prompt-jailbreak", false)));
        when(llmClient.completeDetail(any(), any()))
                .thenReturn(new PromptLlmClient.CompleteResult("{\"hit_rule\": true}", null));

        List<SignalDto> signals = runner(true, false).run("default", ctx());

        assertEquals(1, signals.size());
        assertEquals("PROMPT_INJECTION", signals.get(0).ruleId());
        assertEquals("deny", signals.get(0).intentAction());
        assertEquals(30, signals.get(0).score());
        assertEquals("full", signals.get(0).enforceMode());
    }

    @Test
    void sharedAuditParseErrorCountsOneLlmMetricAndDoesNotFireAsyncAction() {
        RuleEntry sync = categoryRule("prompt-violent", false);
        RuleEntry async = categoryRule("prompt-jailbreak", true);
        when(cache.rulesForTenant("default")).thenReturn(List.of(sync, async));
        when(llmClient.completeDetail(any(), any()))
                .thenReturn(new PromptLlmClient.CompleteResult("<html>502</html>", null));

        List<SignalDto> signals = runner(false, true).run("default", ctx());

        assertEquals(1, signals.size());
        assertEquals("PROMPT_LLM_UNAVAILABLE", signals.get(0).ruleId());
        verify(llmClient, times(1)).completeDetail(any(), any());
        verify(asyncActions, never()).executeIfConfigured(any(), any(), any());
        assertEquals(
                1.0,
                meterRegistry.get("virbius.prompt_category")
                        .tag("outcome", "parse_error")
                        .counter()
                        .count());
        assertEquals(
                1.0,
                meterRegistry.get("virbius.prompt_category.lane")
                        .tag("lane", "sync")
                        .tag("decision", "fail_closed_signal")
                        .counter()
                        .count());
        assertEquals(
                1.0,
                meterRegistry.get("virbius.prompt_category.lane")
                        .tag("lane", "async")
                        .tag("decision", "fail_closed_async_skip")
                        .counter()
                        .count());
    }

    @Test
    void categoryLabelsAreTrimmedCaseInsensitiveAndFallbackToTriggeredId() {
        when(cache.rulesForTenant("default"))
                .thenReturn(List.of(categoryRule("prompt-jailbreak", false)));
        when(llmClient.completeDetail(any(), any()))
                .thenReturn(new PromptLlmClient.CompleteResult(
                        "{\"hit_rule\": true, \"triggered_id\": \" JailBreak \"}", null));

        List<SignalDto> signals = runner(true, false).run("default", ctx());
        assertEquals(1, signals.size());
        assertEquals("prompt-jailbreak", signals.get(0).ruleId());
        assertEquals("full", signals.get(0).enforceMode());

        when(llmClient.completeDetail(any(), any()))
                .thenReturn(new PromptLlmClient.CompleteResult(
                        "{\"hit_rule\": true, \"triggered_id\": \"Jailbreak\", \"reason\": \"verbose explanation\"}", null));
        signals = runner(true, false).run("default", ctx());
        assertEquals(1, signals.size());
        assertEquals("prompt-jailbreak", signals.get(0).ruleId());
    }

    @Test
    void roleScopeSkipsGuardWithoutAffectingOtherRoles() {
        RuleEntry outputOnly = categoryRule(
                "prompt-pii", false, Map.of("bind_scope", "global", "roles", List.of("output")));
        when(cache.rulesForTenant("default")).thenReturn(List.of(outputOnly));
        MatchContext input = MatchContext.forToolCall(
                "content", null, null, null, "sess", Map.of("role", "input"), "chat_input");

        assertTrue(runner(true, false).run("default", input).isEmpty());
        verify(llmClient, never()).completeDetail(any(), any());
    }

    @Test
    void longPromptTilesFullCoverageWindowsWithoutGaps() {
        when(cache.rulesForTenant("default"))
                .thenReturn(List.of(categoryRule("prompt-jailbreak", false)));
        when(llmClient.completeDetail(any(), any())).thenReturn(clean());
        String content = "abcdefghijklmnopqrstuvwxyz";

        assertTrue(runner(true, false, 8).run("default", ctx(content)).isEmpty());

        ArgumentCaptor<String> scanned = ArgumentCaptor.forClass(String.class);
        verify(llmClient, times(4)).completeDetail(any(), scanned.capture());
        assertEquals(
                List.of("abcdefgh", "ijklmnop", "qrstuvwx", "stuvwxyz"),
                scanned.getAllValues());
        assertEquals(
                1.0,
                meterRegistry.get("virbius.prompt_category.lane")
                        .tag("lane", "sync")
                        .tag("decision", "clean_skipped")
                        .counter()
                        .count());
    }

    @Test
    void longPromptFindsPayloadInFormerThreeWindowGap() {
        when(cache.rulesForTenant("default"))
                .thenReturn(List.of(categoryRule("prompt-jailbreak", false)));
        when(llmClient.completeDetail(any(), any())).thenAnswer(invocation -> {
            String scanned = invocation.getArgument(1, String.class);
            return scanned.contains("HIT") ? audit("Jailbreak") : clean();
        });

        // Position 58 is outside the old head[0,8)/tail[92,100)/middle[46,54) windows.
        String content = contentWithHitAt(100, 58);
        List<SignalDto> signals = runner(true, false, 8).run("default", ctx(content));

        assertEquals(1, signals.size());
        assertEquals("prompt-jailbreak", signals.get(0).ruleId());
    }

    @Test
    void longPromptDeduplicatesAnIdenticalMiddleWindow() {
        when(cache.rulesForTenant("default"))
                .thenReturn(List.of(categoryRule("prompt-jailbreak", false)));
        when(llmClient.completeDetail(any(), any())).thenReturn(clean());

        runner(true, false, 8).run("default", ctx("abcdefghi"));

        ArgumentCaptor<String> scanned = ArgumentCaptor.forClass(String.class);
        verify(llmClient, times(2)).completeDetail(any(), scanned.capture());
        assertEquals(List.of("abcdefgh", "bcdefghi"), scanned.getAllValues());
    }

    @Test
    void longPromptDetectsHitsInEachWindowAndDeduplicatesRules() {
        when(cache.rulesForTenant("default"))
                .thenReturn(List.of(categoryRule("prompt-jailbreak", false)));
        when(llmClient.completeDetail(any(), any())).thenAnswer(invocation -> {
            String content = invocation.getArgument(1, String.class);
            return content.contains("HIT") ? audit("Jailbreak") : clean();
        });

        for (int position : List.of(0, 12, 23)) {
            List<SignalDto> signals = runner(true, false, 8)
                    .run("default", ctx(contentWithHitAt(26, position)));
            assertEquals(1, signals.size());
            assertEquals("prompt-jailbreak", signals.get(0).ruleId());
        }
        verify(llmClient, times(12)).completeDetail(any(), any());

        List<SignalDto> repeated = runner(true, false, 8)
                .run("default", ctx("HITaaaaaaaaaHITaaaaaaaaHITaaa"));
        assertEquals(1, repeated.size());
        assertEquals("prompt-jailbreak", repeated.get(0).ruleId());
        verify(llmClient, times(16)).completeDetail(any(), any());
    }

    @Test
    void longPromptUsesActionMergeForEffectivePrimarySelection() {
        RuleEntry dryHigh = rule("prompt-violent", 90, "deny", "dry_run");
        RuleEntry fullLow = rule("prompt-jailbreak", 60, "deny", "full");
        when(cache.rulesForTenant("default")).thenReturn(List.of(dryHigh, fullLow));
        String content = "abcdefghijklmnopqrstuvwxyz";
        String head = content.substring(0, 8);
        String tail = content.substring(content.length() - 8);
        when(llmClient.completeDetail(any(), any())).thenAnswer(invocation -> {
            String scanned = invocation.getArgument(1, String.class);
            if (head.equals(scanned)) {
                return audit("Violent");
            }
            if (tail.equals(scanned)) {
                return audit("Jailbreak");
            }
            return clean();
        });

        List<SignalDto> signals = runner(true, false, 8).run("default", ctx(content));

        assertEquals(1, signals.size());
        assertEquals("prompt-jailbreak", signals.get(0).ruleId());
        assertEquals(60, signals.get(0).score());
        assertEquals("full", signals.get(0).enforceMode());
    }

    @Test
    void longPromptAllowSuppressionKeepsFinalAllowAction() {
        RuleEntry allow = rule("prompt-violent", 0, "allow", "full");
        RuleEntry deny = rule("prompt-jailbreak", 100, "deny", "full");
        when(cache.rulesForTenant("default")).thenReturn(List.of(allow, deny));
        String content = "abcdefghijklmnopqrstuvwxyz";
        String head = content.substring(0, 8);
        String tail = content.substring(content.length() - 8);
        when(llmClient.completeDetail(any(), any())).thenAnswer(invocation -> {
            String scanned = invocation.getArgument(1, String.class);
            if (head.equals(scanned)) {
                return audit("Violent");
            }
            if (tail.equals(scanned)) {
                return audit("Jailbreak");
            }
            return clean();
        });

        List<SignalDto> signals = runner(true, false, 8).run("default", ctx(content));

        assertEquals(1, signals.size());
        assertEquals("prompt-violent", signals.get(0).ruleId());
        assertEquals("allow", signals.get(0).intentAction());
        PolicyMerger.PolicyMergeResult merged =
                new PolicyMerger(cache).merge("default", "sess", signals);
        assertEquals("allow", merged.decision().effectiveAction());
        assertEquals(0, merged.decision().maxRiskScore());
    }

    @Test
    void longPromptFailuresKeepKnownHitsAndShareScanWithAsyncLane() {
        RuleEntry sync = categoryRule("prompt-violent", false);
        RuleEntry async = categoryRule("prompt-jailbreak", true);
        when(cache.rulesForTenant("default")).thenReturn(List.of(sync, async));
        String content = "abcdefghijklmnopqrstuvwxyz";
        String head = content.substring(0, 8);
        String tail = content.substring(content.length() - 8);
        when(llmClient.completeDetail(any(), any())).thenAnswer(invocation -> {
            String scanned = invocation.getArgument(1, String.class);
            if (head.equals(scanned)) {
                return new PromptLlmClient.CompleteResult("", "connection refused");
            }
            if (tail.equals(scanned)) {
                return audit("Jailbreak");
            }
            return clean();
        });

        assertTrue(runner(true, true, 8).run("default", ctx(content)).isEmpty());
        verify(llmClient, times(4)).completeDetail(any(), any());
        verify(asyncActions, times(1)).executeIfConfigured(any(), any(), any());

        when(cache.rulesForTenant("default"))
                .thenReturn(List.of(categoryRule("prompt-jailbreak", false)));
        List<SignalDto> knownHit = runner(false, false, 8).run("default", ctx(content));
        assertEquals(1, knownHit.size());
        assertEquals("prompt-jailbreak", knownHit.get(0).ruleId());
    }

    @Test
    void longPromptAllFailuresProduceOneFailClosedSignal() {
        when(cache.rulesForTenant("default"))
                .thenReturn(List.of(categoryRule("prompt-jailbreak", false)));
        when(llmClient.completeDetail(any(), any()))
                .thenReturn(new PromptLlmClient.CompleteResult("", "connection refused"));

        List<SignalDto> signals = runner(false, false, 8)
                .run("default", ctx("abcdefghijklmnopqrstuvwxyz"));

        assertEquals(1, signals.size());
        assertEquals("PROMPT_LLM_UNAVAILABLE", signals.get(0).ruleId());
        verify(llmClient, times(4)).completeDetail(any(), any());
    }

    @Test
    void failClosedWinsOverEffectiveAllowHitInAnotherWindow() {
        RuleEntry allow = rule("prompt-violent", 0, "allow", "full");
        when(cache.rulesForTenant("default")).thenReturn(List.of(allow));
        String content = "abcdefghijklmnopqrstuvwxyz";
        String head = content.substring(0, 8);
        String tail = content.substring(content.length() - 8);
        when(llmClient.completeDetail(any(), any())).thenAnswer(invocation -> {
            String scanned = invocation.getArgument(1, String.class);
            if (head.equals(scanned)) {
                return new PromptLlmClient.CompleteResult("", "connection refused");
            }
            if (tail.equals(scanned)) {
                return audit("Violent");
            }
            return clean();
        });

        List<SignalDto> signals = runner(false, false, 8).run("default", ctx(content));

        assertEquals(1, signals.size());
        assertEquals("PROMPT_LLM_UNAVAILABLE", signals.get(0).ruleId());
        assertEquals("deny", signals.get(0).intentAction());
        assertEquals("full", signals.get(0).enforceMode());
    }

    @Test
    void failClosedWinsOverDryRunDenyHitInAnotherWindow() {
        when(cache.rulesForTenant("default"))
                .thenReturn(List.of(categoryRule(
                        "prompt-violent", false, "dry_run", 0, Map.of("bind_scope", "global"))));
        String content = "abcdefghijklmnopqrstuvwxyz";
        String head = content.substring(0, 8);
        String tail = content.substring(content.length() - 8);
        when(llmClient.completeDetail(any(), any())).thenAnswer(invocation -> {
            String scanned = invocation.getArgument(1, String.class);
            if (head.equals(scanned)) {
                return new PromptLlmClient.CompleteResult("", "connection refused");
            }
            if (tail.equals(scanned)) {
                return audit("Violent");
            }
            return clean();
        });

        List<SignalDto> signals = runner(false, false, 8).run("default", ctx(content));

        assertEquals(1, signals.size());
        assertEquals("PROMPT_LLM_UNAVAILABLE", signals.get(0).ruleId());
        assertEquals("dry_run", signals.get(0).enforceMode());
    }

    private PromptRunner runner(boolean failOpen, boolean runAsyncInline) {
        return runner(failOpen, runAsyncInline, 2048);
    }

    private PromptRunner runner(boolean failOpen, boolean runAsyncInline, int windowChars) {
        PromptLlmProperties llmProps = new PromptLlmProperties(
                "http://127.0.0.1:11434", "m", "/v1/chat/completions", 3000, failOpen,
                "<|im_start|>", "", "audit",
                Map.of("Jailbreak", "prompt-jailbreak", "Violent", "prompt-violent"),
                new PromptLlmProperties.LongPrompt(windowChars));
        PromptJudgeProperties judgeProps =
                new PromptJudgeProperties("neohorse-4b", 1000, 16, 24000, 4000, Map.of());
        TenantAwareTaskExecutor executor = mock(TenantAwareTaskExecutor.class);
        if (runAsyncInline) {
            doAnswer(invocation -> {
                        invocation.getArgument(1, Runnable.class).run();
                        return null;
                    })
                    .when(executor)
                    .submit(anyString(), any(Runnable.class));
        }
        return new PromptRunner(
                cache,
                llmProps,
                llmClient,
                new PromptAuditJsonParser(new ObjectMapper()),
                new PromptCategoryResolver(llmProps),
                meterRegistry,
                executor,
                asyncActions,
                new PromptJudgeBackendRegistry(List.of(), judgeProps),
                judgeProps);
    }

    private static PromptLlmClient.CompleteResult audit(String category) {
        return new PromptLlmClient.CompleteResult(
                "{\"hit_rule\":true,\"triggered_id\":\"" + category + "\"}", null);
    }

    private static MatchContext ctx() {
        return MatchContext.forToolCall(
                "content", null, null, null, "sess", Map.of("role", "tool_call"), "read_file");
    }

    private static MatchContext ctx(String content) {
        return MatchContext.forToolCall(
                content, null, null, null, "sess", Map.of("role", "tool_call"), "read_file");
    }

    private static PromptLlmClient.CompleteResult clean() {
        return new PromptLlmClient.CompleteResult(
                "{\"hit_rule\":false,\"triggered_id\":\"none\"}", null);
    }

    private static String contentWithHitAt(int length, int position) {
        char[] chars = new char[length];
        java.util.Arrays.fill(chars, 'a');
        return new String(chars, 0, position) + "HIT" + new String(chars, position + 3, length - position - 3);
    }

    private static RuleEntry rule(String ruleId, int risk, String intent, String enforceMode) {
        return new RuleEntry(
                "default", ruleId, 1, "cloud", "prompt", ruleId.toUpperCase(),
                risk, intent, enforceMode, 0, enforceMode, "category", Map.of("bind_scope", "global"),
                false, null);
    }

    private static String sessionFor(int pct, boolean inBucket) {
        for (int i = 0; i < 10000; i++) {
            String sid = "sess-" + i;
            if (ActionMerge.inCanaryBucket(sid, pct) == inBucket) {
                return sid;
            }
        }
        throw new IllegalStateException("no session bucket found for pct=" + pct);
    }

    private static RuleEntry categoryRule(String ruleId, boolean async) {
        return categoryRule(ruleId, async, Map.of("bind_scope", "global"));
    }

    private static RuleEntry categoryRule(String ruleId, boolean async, Map<String, Object> scope) {
        return categoryRule(ruleId, async, "full", 0, scope);
    }

    private static RuleEntry categoryRule(
            String ruleId, boolean async, String enforceMode, int canaryPercent, Map<String, Object> scope) {
        return new RuleEntry(
                "default", ruleId, 1, "cloud", "prompt", ruleId.toUpperCase(),
                100, "deny", enforceMode, canaryPercent, enforceMode, "category", scope,
                async, async ? "{}" : null);
    }
}
