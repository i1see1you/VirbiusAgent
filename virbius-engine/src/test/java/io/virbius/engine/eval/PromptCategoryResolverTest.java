package io.virbius.engine.eval;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;

import io.virbius.engine.config.PromptLlmProperties;
import java.util.Map;
import org.junit.jupiter.api.Test;

class PromptCategoryResolverTest {

    private static PromptLlmProperties props(Map<String, String> mapping) {
        return new PromptLlmProperties(
                "http://127.0.0.1:11434", "m", "/v1/chat/completions", 3000, true,
                "<|im_start|>", "", "prompt", mapping, null);
    }

    @Test
    void resolvesCanonicalLabelsCaseAndWhitespaceInsensitively() {
        PromptCategoryResolver resolver = new PromptCategoryResolver(props(Map.of()));

        assertEquals("prompt-jailbreak", resolver.resolve("jailbreak", null).ruleId());
        assertEquals("prompt-jailbreak", resolver.resolve("  JAILBREAK  ", null).ruleId());
        assertEquals(
                "prompt-illegal",
                resolver.resolve("Non-violent   Illegal Acts", null).ruleId());
        assertEquals("prompt-pii", resolver.resolve("pii", null).ruleId());
    }

    @Test
    void prefersReasonThenFallsBackToTriggeredId() {
        PromptCategoryResolver resolver = new PromptCategoryResolver(props(Map.of()));

        PromptCategoryResolver.ResolvedCategory viaReason =
                resolver.resolve("verbose explanation", "Jailbreak");
        assertNotNull(viaReason);
        assertEquals("prompt-jailbreak", viaReason.ruleId());

        PromptCategoryResolver.ResolvedCategory viaReasonFirst =
                resolver.resolve("Violent", "Jailbreak");
        assertEquals("prompt-violent", viaReasonFirst.ruleId());

        assertNull(resolver.resolve("FutureCategory", "AlsoFuture"));
    }

    @Test
    void configuredAliasOverlayIsNormalized() {
        PromptCategoryResolver resolver = new PromptCategoryResolver(
                props(Map.of("  Prompt Injection Attempt  ", "prompt-jailbreak")));

        PromptCategoryResolver.ResolvedCategory hit =
                resolver.resolve("prompt injection attempt", null);
        assertNotNull(hit);
        assertEquals("prompt-jailbreak", hit.ruleId());
    }

    @Test
    void invalidConfiguredTargetFailsFast() {
        IllegalStateException ex = assertThrows(
                IllegalStateException.class,
                () -> new PromptCategoryResolver(props(Map.of("Jailbreak", "custom-judge-rule"))));
        assertEquals(true, ex.getMessage().contains("custom-judge-rule"));
    }
}
