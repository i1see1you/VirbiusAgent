package io.virbius.engine.eval;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ArrayNode;
import com.fasterxml.jackson.databind.node.ObjectNode;
import com.sun.net.httpserver.HttpServer;
import io.virbius.engine.config.PromptLlmProperties;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import java.util.concurrent.atomic.AtomicReference;
import org.junit.jupiter.api.Test;

class PromptLlmClientTest {

    @Test
    void sendsMaxTokensCapToLimitClassifierOutput() throws Exception {
        ObjectMapper mapper = new ObjectMapper();
        AtomicReference<String> requestBody = new AtomicReference<>();
        HttpServer server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        server.createContext("/v1/chat/completions", exchange -> {
            requestBody.set(new String(exchange.getRequestBody().readAllBytes(), StandardCharsets.UTF_8));
            ObjectNode root = mapper.createObjectNode();
            ArrayNode choices = root.putArray("choices");
            ObjectNode message = choices.addObject().putObject("message");
            message.put("content", "{\"hit_rule\":false,\"triggered_id\":\"none\"}");
            byte[] response = mapper.writeValueAsBytes(root);
            exchange.getResponseHeaders().add("Content-Type", "application/json");
            exchange.sendResponseHeaders(200, response.length);
            exchange.getResponseBody().write(response);
            exchange.close();
        });
        server.start();
        try {
            String base = "http://127.0.0.1:" + server.getAddress().getPort();
            PromptLlmProperties props = new PromptLlmProperties(
                    base, "m", "/v1/chat/completions", 3000, true,
                    "<|im_start|>", "", "audit", Map.of(),
                    new PromptLlmProperties.LongPrompt(2048, 128), 64);
            PromptLlmClient client = new PromptLlmClient(props, mapper);

            PromptLlmClient.CompleteResult result = client.completeDetail("audit", "hello");

            assertNull(result.error());
            JsonNode sent = mapper.readTree(requestBody.get());
            assertEquals(64, sent.path("max_tokens").asInt());
            assertEquals(0, sent.path("temperature").asInt());
        } finally {
            server.stop(0);
        }
    }
}
