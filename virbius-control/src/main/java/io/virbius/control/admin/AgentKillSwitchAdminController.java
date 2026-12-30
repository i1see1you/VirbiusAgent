package io.virbius.control.admin;

import io.virbius.control.common.response.ApiResult;
import io.virbius.control.service.AgentKillSwitchService;
import java.util.List;
import java.util.Map;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

/** Admin API for the MVP agent kill switch (block new calls by tenant+app_id). */
@RestController
@RequestMapping("/api/v1/admin/tenants/{tenantId}")
public class AgentKillSwitchAdminController {

    private final AgentKillSwitchService service;

    public AgentKillSwitchAdminController(AgentKillSwitchService service) {
        this.service = service;
    }

    public record ReasonRequest(String reason) {}

    @PostMapping("/agents/{appId}/kill")
    public ApiResult<Map<String, Object>> kill(
            @PathVariable("tenantId") String tenantId,
            @PathVariable("appId") String appId,
            @RequestBody(required = false) ReasonRequest body) {
        String reason = body != null ? body.reason() : null;
        return ApiResult.ok(service.kill(tenantId, appId, reason));
    }

    @PostMapping("/agents/{appId}/release")
    public ApiResult<Map<String, Object>> release(
            @PathVariable("tenantId") String tenantId,
            @PathVariable("appId") String appId,
            @RequestBody(required = false) ReasonRequest body) {
        String reason = body != null ? body.reason() : null;
        return ApiResult.ok(service.release(tenantId, appId, reason));
    }

    @GetMapping("/agent-kills")
    public ApiResult<List<Map<String, Object>>> list(
            @PathVariable("tenantId") String tenantId,
            @RequestParam(value = "status", required = false) String status) {
        return ApiResult.ok(service.list(tenantId, status));
    }

    @GetMapping("/agent-kills/history")
    public ApiResult<List<Map<String, Object>>> history(
            @PathVariable("tenantId") String tenantId,
            @RequestParam(value = "limit", defaultValue = "100") int limit) {
        return ApiResult.ok(service.history(tenantId, limit));
    }
}
