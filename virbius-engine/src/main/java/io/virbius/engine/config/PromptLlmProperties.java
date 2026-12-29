package io.virbius.engine.config;

import java.util.Collections;
import java.util.Map;
import org.springframework.boot.context.properties.ConfigurationProperties;
import org.springframework.boot.context.properties.bind.ConstructorBinding;

@ConfigurationProperties(prefix = "virbius.prompt-llm")
public record PromptLlmProperties(
        String baseUrl,
        String model,
        String apiPath,
        int timeoutMs,
        boolean failOpen,
        String imStart,
        String imEnd,
        String systemPrompt,
        Map<String, String> categoryRuleMapping,
        LongPrompt longPrompt,
        int maxTokens) {

    private static final int DEFAULT_MAX_TOKENS = 128;
    private static final int DEFAULT_WINDOW_CHARS = 2048;
    private static final int DEFAULT_OVERLAP_CHARS = 128;

    /** Backward-compatible constructor for callers/tests that predate maxTokens. */
    public PromptLlmProperties(
            String baseUrl,
            String model,
            String apiPath,
            int timeoutMs,
            boolean failOpen,
            String imStart,
            String imEnd,
            String systemPrompt,
            Map<String, String> categoryRuleMapping,
            LongPrompt longPrompt) {
        this(baseUrl, model, apiPath, timeoutMs, failOpen, imStart, imEnd, systemPrompt,
                categoryRuleMapping, longPrompt, DEFAULT_MAX_TOKENS);
    }

    @ConstructorBinding
    public PromptLlmProperties {
        if (baseUrl == null || baseUrl.isBlank()) {
            baseUrl = "http://127.0.0.1:11434";
        }
        if (model == null || model.isBlank()) {
            model = "virbiusguard";
        }
        if (apiPath == null || apiPath.isBlank()) {
            apiPath = "/v1/chat/completions";
        }
        if (timeoutMs <= 0) {
            timeoutMs = 3000;
        }
        if (imStart == null || imStart.isBlank()) {
            imStart = "<|im_start|>";
        }
        if (imEnd == null) {
            imEnd = "";
        }
        if (categoryRuleMapping == null) {
            categoryRuleMapping = Collections.emptyMap();
        }
        if (longPrompt == null) {
            longPrompt = new LongPrompt(DEFAULT_WINDOW_CHARS, DEFAULT_OVERLAP_CHARS);
        }
        if (maxTokens <= 0) {
            maxTokens = DEFAULT_MAX_TOKENS;
        }
    }

    /**
     * Bounded window plan for long prompt content. Each window holds at most
     * {@code windowChars} Java UTF-16 code units and adjacent windows overlap by
     * {@code overlapChars} so an injection cannot be split across a boundary.
     */
    public record LongPrompt(int windowChars, int overlapChars) {

        /** Backward-compatible constructor: no overlap. */
        public LongPrompt(int windowChars) {
            this(windowChars, 0);
        }

        public LongPrompt {
            if (windowChars <= 0) {
                windowChars = DEFAULT_WINDOW_CHARS;
            }
            if (overlapChars < 0) {
                overlapChars = 0;
            }
            if (overlapChars >= windowChars) {
                overlapChars = Math.max(0, windowChars - 1);
            }
        }
    }
}
