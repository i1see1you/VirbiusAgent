package io.virbius.engine.eval;

import io.virbius.engine.config.PromptLlmProperties;
import java.util.ArrayList;
import java.util.List;

/**
 * Plans bounded, full-coverage scan windows over prompt content.
 *
 * <p>Short content ({@code length <= windowChars}) is sent as one {@code whole}
 * window. Longer content is tiled from offset 0 with step
 * {@code windowChars - overlapChars}, and the final window is aligned to the
 * end of the content. Unlike the previous head/tail/middle MVP, the union of
 * all windows always covers every character; overlapping adjacent windows also
 * prevent a payload from being split exactly on a window boundary.
 */
public final class PromptCategoryWindows {

    public record Window(String kind, int start, int end, String content) {}

    private PromptCategoryWindows() {}

    public static List<Window> plan(String content, PromptLlmProperties.LongPrompt config) {
        int windowChars = config != null ? config.windowChars() : 2048;
        int overlapChars = config != null ? config.overlapChars() : 0;
        int length = content.length();
        if (length <= windowChars) {
            return List.of(new Window("whole", 0, length, content));
        }
        int overlap = Math.max(0, Math.min(overlapChars, windowChars - 1));
        int step = Math.max(1, windowChars - overlap);
        List<Window> windows = new ArrayList<>();
        int start = 0;
        while (true) {
            if (start + windowChars >= length) {
                int alignedStart = Math.max(0, length - windowChars);
                add(windows, new Window("tail", alignedStart, length, content.substring(alignedStart)));
                break;
            }
            String kind = windows.isEmpty() ? "head" : "window";
            add(windows, new Window(kind, start, start + windowChars, content.substring(start, start + windowChars)));
            start += step;
        }
        return windows;
    }

    private static void add(List<Window> windows, Window candidate) {
        for (Window window : windows) {
            if (window.start() == candidate.start() && window.end() == candidate.end()) {
                return;
            }
        }
        windows.add(candidate);
    }
}
