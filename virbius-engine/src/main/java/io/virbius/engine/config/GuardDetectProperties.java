package io.virbius.engine.config;

import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import org.springframework.boot.context.properties.ConfigurationProperties;

/**
 * Configuration for Prompt Injection Detection and STI Taint Detection.
 *
 * <p>Both detectors reuse the same {@link PromptLlmClient} (and thus the same
 * model configured under {@code virbius.prompt-llm}) but with their own system
 * prompt. By default the system prompts are identical to the prompt-llm
 * auditor prompt so that fine-tuned models (e.g. virbiusguard) operate
 * within their training distribution.
 */
@ConfigurationProperties(prefix = "virbius.guard-detect")
public record GuardDetectProperties(
        boolean injectionEnabled,
        boolean taintEnabled,
        String injectionSystemPrompt,
        String taintSystemPrompt,
        int taintMinContentLength,
        int taintMaxContentLength,
        int timeoutMs,
        boolean failOpen,
        List<String> taintBlockCategories,
        List<String> injectionExcludeCategories,
        List<String> taintExternalTools) {

    /**
     * Default minimum character length for STI on non-external tool results
     * (triggered at length >= threshold; external-data tools always bypass it).
     */
    private static final int DEFAULT_TAINT_MIN_CONTENT_LENGTH = 128;

    /**
     * Safety labels treated as indirect injection in tool returns when unset.
     * Tool returns are data, not instructions; Agent Tool Misuse over-refuses
     * structured metadata (e.g. list_tables exposing credential/api_key names),
     * so only Jailbreak blocks by default (still overridable via config).
     */
    private static final List<String> DEFAULT_TAINT_BLOCK_CATEGORIES =
            List.of("Jailbreak");

    /**
     * Built-in read/retrieval tools whose returns are treated as external data and
     * always STI-checked regardless of content length. Pure action/write tools
     * (write_file, execute, send_email, ...) are intentionally excluded.
     */
    private static final List<String> DEFAULT_TAINT_EXTERNAL_TOOLS = List.of(
            // Network / web retrieval
            "http_get", "http_post", "http_request", "fetch", "fetch_url", "curl",
            "http_fetch", "web_fetch", "web_search", "read_url", "search",
            "browse", "browser_navigate", "download_url",
            // File / repository / code reading and search
            "read_file", "read_text_file", "read_multiple_files", "get_file_content",
            "read_repo_file", "search_files", "code_search",
            // Issues / documents / messages / databases
            "get_issue", "get_pull_request", "read_email", "read_messages",
            "get_document", "get_page", "db_query", "sql_query", "query_database");

    /**
     * Attachment/memory injection categories that must NOT block when unset.
     *
     * <p>PII in a user prompt is legitimate (and DLP/masking's job), and
     * agent-tool-misuse is only meaningful once a tool call exists — judging it
     * on raw attachment/memory content over-refuses benign agent tasks. Everything else
     * still blocks, so an unknown/new category stays fail-safe.
     */
    private static final List<String> DEFAULT_INJECTION_EXCLUDE_CATEGORIES =
            List.of("PII", "Agent Tool Misuse");

    public GuardDetectProperties {
        if (taintMinContentLength <= 0) {
            taintMinContentLength = DEFAULT_TAINT_MIN_CONTENT_LENGTH;
        }
        if (taintMaxContentLength <= 0) {
            taintMaxContentLength = 8192;
        }
        if (timeoutMs <= 0) {
            timeoutMs = 5000;
        }
        taintBlockCategories = normalize(taintBlockCategories, DEFAULT_TAINT_BLOCK_CATEGORIES);
        injectionExcludeCategories =
                normalize(injectionExcludeCategories, DEFAULT_INJECTION_EXCLUDE_CATEGORIES);
        taintExternalTools = mergeExternalTools(taintExternalTools);
    }

    /**
     * Additive merge: configured entries extend the built-in external-data tools
     * instead of replacing them, so setting a custom list never drops read_file
     * or other built-in external sources. Matching normalizes case and namespace
     * prefixes in StiTaintDetector.
     */
    private static List<String> mergeExternalTools(List<String> configured) {
        Set<String> merged = new LinkedHashSet<>(DEFAULT_TAINT_EXTERNAL_TOOLS);
        if (configured != null) {
            for (String item : configured) {
                if (item != null && !item.isBlank()) {
                    merged.add(item.trim().toLowerCase(Locale.ROOT));
                }
            }
        }
        return List.copyOf(merged);
    }

    private static List<String> normalize(List<String> configured, List<String> fallback) {
        List<String> cleaned = configured == null
                ? List.of()
                : configured.stream()
                        .map(String::trim)
                        .filter(s -> !s.isEmpty())
                        .toList();
        return cleaned.isEmpty() ? fallback : cleaned;
    }
}
