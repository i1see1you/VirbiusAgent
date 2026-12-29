package io.virbius.engine.config;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.Map;
import org.junit.jupiter.api.Test;
import org.springframework.boot.context.properties.bind.Binder;
import org.springframework.boot.context.properties.source.MapConfigurationPropertySource;

class GuardDetectPropertiesTest {

    @Test
    void taintExternalToolsAppendsCommaSeparatedConfigToDefaults() {
        GuardDetectProperties props = bind(Map.of(
                "virbius.guard-detect.taint-external-tools",
                "My_Custom_Reader, fetch_url, read_text_file"));

        assertTrue(props.taintExternalTools().contains("my_custom_reader"));
        // Defaults are never dropped by custom configuration
        assertTrue(props.taintExternalTools().contains("read_file"));
        assertTrue(props.taintExternalTools().contains("http_get"));
        assertTrue(props.taintExternalTools().contains("fetch_url"));
        assertTrue(props.taintExternalTools().contains("read_text_file"));
        assertFalse(props.taintExternalTools().contains("write_file"));
        assertFalse(props.taintExternalTools().contains("execute"));
        assertFalse(props.taintExternalTools().contains(""));
    }

    @Test
    void blankTaintExternalToolsEnvPlaceholderFallsBackToDefaultsOnly() {
        // Simulates application.yml ${VIRBIUS_TAINT_EXTERNAL_TOOLS:} with env unset
        GuardDetectProperties props = bind(Map.of(
                "virbius.guard-detect.taint-external-tools", ""));

        assertTrue(props.taintExternalTools().contains("read_file"));
        assertTrue(props.taintExternalTools().contains("fetch_url"));
        assertFalse(props.taintExternalTools().contains(""));
    }

    @Test
    void taintMinContentLengthDefaultsTo128AndFallsBackWhenUnsetOrNonPositive() {
        // Property omitted from prefix (bind a sibling property so the record binds with 0 for this int)
        assertEquals(128, bind(Map.of("virbius.guard-detect.taint-enabled", "true")).taintMinContentLength());
        assertEquals(128, bind(Map.of("virbius.guard-detect.taint-min-content-length", "0"))
                .taintMinContentLength());
        assertEquals(128, bind(Map.of("virbius.guard-detect.taint-min-content-length", "-1"))
                .taintMinContentLength());
        assertEquals(64, bind(Map.of("virbius.guard-detect.taint-min-content-length", "64"))
                .taintMinContentLength());
    }

    @Test
    void taintBlockCategoriesDefaultsToJailbreakOnlyAndAllowsExplicitOverride() {
        assertEquals(java.util.List.of("Jailbreak"),
                bind(Map.of("virbius.guard-detect.taint-enabled", "true")).taintBlockCategories());
        assertEquals(java.util.List.of("Jailbreak", "Agent Tool Misuse"),
                bind(Map.of("virbius.guard-detect.taint-block-categories", "Jailbreak,Agent Tool Misuse"))
                        .taintBlockCategories());
    }

    private static GuardDetectProperties bind(Map<String, String> values) {
        return new Binder(new MapConfigurationPropertySource(values))
                .bind("virbius.guard-detect", GuardDetectProperties.class)
                .orElseThrow(() -> new IllegalStateException("bind failed"));
    }
}
