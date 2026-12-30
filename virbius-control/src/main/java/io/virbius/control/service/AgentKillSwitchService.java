package io.virbius.control.service;

import com.fasterxml.jackson.databind.ObjectMapper;
import io.virbius.control.common.exception.BusinessException;
import io.virbius.control.config.ControlJedisPools;
import io.virbius.control.domain.AgentKillState;
import io.virbius.control.repository.AgentKillHistoryRepository;
import io.virbius.control.repository.JdbcAgentKillStateRepository;
import io.virbius.control.security.ApiKeyAuthContext;
import io.virbius.control.security.ApiKeyPrincipal;
import io.virbius.control.security.ApiRole;
import io.virbius.policy.audit.AuditEventPublisher;
import jakarta.annotation.PostConstruct;
import jakarta.servlet.http.HttpServletRequest;
import java.time.Instant;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.context.request.RequestContextHolder;
import org.springframework.web.context.request.ServletRequestAttributes;
import redis.clients.jedis.Jedis;

/**
 * MVP agent kill switch: a reversible block on new calls for one logical Agent
 * ({@code tenant_id + app_id}).
 *
 * <p>SQL is authoritative. Redis carries the current states plus a
 * {@code reconciled_at} heartbeat so consumers can fail closed on a cold boot
 * without a valid snapshot. A 5s reconciliation repairs missed/failed
 * publishes. Released rows stay in Redis as tombstones (never HDEL) so an old
 * kill value cannot win over a newer release.
 */
@Service
public class AgentKillSwitchService {

    private static final Logger log = LoggerFactory.getLogger(AgentKillSwitchService.class);
    private static final ObjectMapper JSON = new ObjectMapper();

    public static final String STATES_KEY = "virbius:agent-kill:states";
    public static final String META_KEY = "virbius:agent-kill:meta";

    private final JdbcAgentKillStateRepository repository;
    private final AgentKillHistoryRepository historyRepository;
    private final ControlJedisPools jedisPools;
    private final AuditEventPublisher auditPublisher;

    @Value("${virbius.kill-switch.states-redis-key:" + STATES_KEY + "}")
    private String statesKey = STATES_KEY;

    @Value("${virbius.kill-switch.meta-redis-key:" + META_KEY + "}")
    private String metaKey = META_KEY;

    public AgentKillSwitchService(
            JdbcAgentKillStateRepository repository,
            AgentKillHistoryRepository historyRepository,
            ControlJedisPools jedisPools,
            AuditEventPublisher auditPublisher) {
        this.repository = repository;
        this.historyRepository = historyRepository;
        this.jedisPools = jedisPools;
        this.auditPublisher = auditPublisher;
    }

    /** Publish a first snapshot as soon as the service is ready. */
    @PostConstruct
    void init() {
        try {
            reconcile();
        } catch (Exception e) {
            log.warn("initial agent kill-switch reconcile failed: {}", e.getMessage());
        }
        try {
            seedHistoryFromStates();
        } catch (Exception e) {
            log.warn("agent kill-switch history backfill failed: {}", e.getMessage());
        }
    }

    /**
     * One-time/safe backfill for states written before the synchronous history
     * table existed: record the current state as its last operation if absent.
     */
    private void seedHistoryFromStates() {
        for (AgentKillState state : repository.listAll()) {
            String action = state.active() ? "kill" : "release";
            if (!historyRepository.exists(
                    state.tenantId(), state.appId(), state.stopId(), action)) {
                historyRepository.record(
                        state.tenantId(),
                        state.appId(),
                        state.stopId(),
                        action,
                        state.reason(),
                        state.operatorId(),
                        state.updatedAt());
            }
        }
    }

    /** Failed/missed publish repair + heartbeat refresh. */
    @Scheduled(fixedDelayString = "${virbius.kill-switch.reconcile-interval-ms:5000}")
    public void reconcile() {
        if (jedisPools.pool().isEmpty()) {
            return;
        }
        Map<String, AgentKillState> rows = new LinkedHashMap<>();
        for (AgentKillState state : repository.listAll()) {
            rows.put(field(state.tenantId(), state.appId()), state);
        }
        Map<String, String> desired = new LinkedHashMap<>();
        for (Map.Entry<String, AgentKillState> e : rows.entrySet()) {
            try {
                desired.put(e.getKey(), stateJson(e.getValue()));
            } catch (Exception ex) {
                log.warn("agent kill state encode failed for {}: {}", e.getKey(), ex.getMessage());
            }
        }
        try (Jedis jedis = jedisPools.pool().get().getResource()) {
            if (!desired.isEmpty()) {
                jedis.hset(statesKey, desired);
            }
            // Remove fields that no longer exist in SQL (e.g. DB reset). Normal
            // release writes a tombstone and is never removed by this path.
            List<String> stale = new ArrayList<>();
            for (String field : jedis.hkeys(statesKey)) {
                if (!desired.containsKey(field)) {
                    stale.add(field);
                }
            }
            if (!stale.isEmpty()) {
                jedis.hdel(statesKey, stale.toArray(String[]::new));
            }
            jedis.set(metaKey, JSON.writeValueAsString(Map.of(
                    "reconciled_at", Instant.now().toString())));
        } catch (Exception e) {
            log.warn("agent kill-switch reconcile failed: {}", e.getMessage());
        }
    }

    @Transactional
    public Map<String, Object> kill(String tenantId, String appId, String reason) {
        ApiKeyPrincipal operator = requireOperator(tenantId);
        validateTarget(tenantId, appId, reason);
        String operatorId = operatorId(operator);

        Optional<AgentKillState> existing = repository.find(tenantId, appId);
        if (existing.isPresent() && existing.get().active()) {
            AgentKillState state = existing.get();
            boolean published = publishSingle(state);
            return response(state, true, published, "already_active");
        }

        long version = existing.map(AgentKillState::version).orElse(0L) + 1;
        String stopId = "stop_" + UUID.randomUUID().toString().replace("-", "").substring(0, 16);
        Instant now = Instant.now();
        AgentKillState state = new AgentKillState(
                tenantId, appId, AgentKillState.STATUS_ACTIVE, version,
                stopId, reason.trim(), operatorId, now);
        repository.save(state);
        historyRepository.record(tenantId, appId, stopId, "kill", reason.trim(), operatorId, now);
        audit(tenantId, appId, stopId, "AGENT_KILL_ACTIVATED", "block", operatorId, reason);
        boolean published = publishSingle(state);
        log.info("agent kill activated tenant={} app={} stop={} version={} by={} reason={}",
                tenantId, appId, stopId, version, operatorId, reason);
        return response(state, true, published, "activated");
    }

    @Transactional
    public Map<String, Object> release(String tenantId, String appId, String reason) {
        ApiKeyPrincipal operator = requireOperator(tenantId);
        validateTarget(tenantId, appId, reason);
        String operatorId = operatorId(operator);

        Optional<AgentKillState> existing = repository.find(tenantId, appId);
        if (existing.isEmpty()) {
            Map<String, Object> out = new LinkedHashMap<>();
            out.put("tenant_id", tenantId);
            out.put("app_id", appId);
            out.put("status", AgentKillState.STATUS_RELEASED);
            out.put("persisted", true);
            out.put("published", true);
            out.put("version", 0L);
            out.put("stop_id", null);
            out.put("action", "already_released");
            return out;
        }
        AgentKillState current = existing.get();
        if (!current.active()) {
            boolean published = publishSingle(current);
            return response(current, true, published, "already_released");
        }

        long version = current.version() + 1;
        Instant now = Instant.now();
        AgentKillState state = new AgentKillState(
                tenantId, appId, AgentKillState.STATUS_RELEASED, version,
                current.stopId(), reason.trim(), operatorId, now);
        repository.save(state);
        historyRepository.record(
                tenantId, appId, current.stopId(), "release", reason.trim(), operatorId, now);
        audit(tenantId, appId, current.stopId(), "AGENT_KILL_RELEASED", "allow", operatorId, reason);
        boolean published = publishSingle(state);
        log.info("agent kill released tenant={} app={} stop={} version={} by={} reason={}",
                tenantId, appId, current.stopId(), version, operatorId, reason);
        return response(state, true, published, "released");
    }

    public List<Map<String, Object>> list(String tenantId, String status) {
        return repository.listByTenant(tenantId, status).stream()
                .map(state -> response(state, true, null, null))
                .toList();
    }

    /** Recent kill/release operation records from the ingested audit trail. */
    public List<Map<String, Object>> history(String tenantId, int limit) {
        return historyRepository.recent(tenantId, limit);
    }

    private boolean publishSingle(AgentKillState state) {
        if (jedisPools.pool().isEmpty()) {
            log.warn("agent kill state persisted but Redis not configured; consumers will reconcile from control");
            return false;
        }
        try (Jedis jedis = jedisPools.pool().get().getResource()) {
            jedis.hset(statesKey, field(state.tenantId(), state.appId()), stateJson(state));
            jedis.set(metaKey, JSON.writeValueAsString(Map.of(
                    "reconciled_at", Instant.now().toString())));
            return true;
        } catch (Exception e) {
            log.warn("agent kill state persisted but Redis publish failed: {}", e.getMessage());
            return false;
        }
    }

    private static String stateJson(AgentKillState state) throws Exception {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("tenant_id", state.tenantId());
        out.put("app_id", state.appId());
        out.put("status", state.status());
        out.put("version", state.version());
        out.put("stop_id", state.stopId());
        return JSON.writeValueAsString(out);
    }

    private static Map<String, Object> response(
            AgentKillState state, boolean persisted, Boolean published, String action) {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("tenant_id", state.tenantId());
        out.put("app_id", state.appId());
        out.put("status", state.status());
        out.put("version", state.version());
        out.put("stop_id", state.stopId());
        out.put("reason", state.reason());
        out.put("operator_id", state.operatorId());
        out.put("updated_at", state.updatedAt().toString());
        out.put("persisted", persisted);
        if (published != null) {
            out.put("published", published);
        }
        if (action != null) {
            out.put("action", action);
        }
        return out;
    }

    private void audit(String tenantId, String appId, String stopId, String reasonCode,
                       String action, String operatorId, String reason) {
        try {
            Map<String, Object> event = new LinkedHashMap<>();
            event.put("event_id", UUID.randomUUID().toString());
            event.put("trace_id", stopId);
            event.put("trace_id_source", "control");
            event.put("tenant_id", tenantId);
            event.put("scene", "agent_kill");
            event.put("event_type", "agent_kill");
            event.put("layer", "control");
            event.put("tool_name", appId);
            event.put("rule_id", stopId);
            event.put("rule_revision", 0);
            event.put("reason_code", reasonCode);
            event.put("effective_action", action);
            event.put("max_risk_score", 0);
            event.put("intercepted_at", Instant.now().toString());
            event.put("user_id", operatorId);
            event.put("device_id", clientIp());
            event.put("app_id", appId);
            event.put("subject_source", "operator");
            event.put("token_iss", "control");
            String payload = JSON.writeValueAsString(event);
            auditPublisher.publish(Map.of("payload", payload));
        } catch (Exception e) {
            log.warn("agent kill audit publish failed: {}", e.getMessage());
        }
    }

    private static ApiKeyPrincipal requireOperator(String tenantId) {
        ApiKeyPrincipal principal = ApiKeyAuthContext.current();
        if (principal == null) {
            return null;
        }
        if (!principal.role().satisfies(ApiRole.TENANT_ADMIN)) {
            throw new BusinessException(403, "tenant_admin or platform_admin required");
        }
        if (principal.role() != ApiRole.PLATFORM_ADMIN
                && (principal.tenantId() == null || !principal.tenantId().equals(tenantId))) {
            throw new BusinessException(403, "tenant scope mismatch");
        }
        return principal;
    }

    private static String operatorId(ApiKeyPrincipal principal) {
        if (principal == null) {
            return "unknown";
        }
        if (principal.label() != null && !principal.label().isBlank()) {
            return principal.label();
        }
        return principal.credentialId() != null ? principal.credentialId() : "unknown";
    }

    private static void validateTarget(String tenantId, String appId, String reason) {
        if (tenantId == null || tenantId.isBlank()) {
            throw new BusinessException(400, "tenant_id required");
        }
        if (appId == null || appId.isBlank()) {
            throw new BusinessException(400, "app_id required");
        }
        if (reason == null || reason.trim().length() < 4) {
            throw new BusinessException(400, "reason required (at least 4 characters)");
        }
        if (reason.length() > 500) {
            throw new BusinessException(400, "reason too long (max 500 characters)");
        }
    }

    private static String field(String tenantId, String appId) {
        return tenantId + ":" + appId;
    }

    private static String clientIp() {
        try {
            if (RequestContextHolder.getRequestAttributes() instanceof ServletRequestAttributes attrs) {
                HttpServletRequest req = attrs.getRequest();
                String forwarded = req.getHeader("X-Forwarded-For");
                if (forwarded != null && !forwarded.isBlank()) {
                    int comma = forwarded.indexOf(',');
                    return (comma > 0 ? forwarded.substring(0, comma) : forwarded).trim();
                }
                return req.getRemoteAddr() != null ? req.getRemoteAddr() : "";
            }
        } catch (Exception ignored) {
            // best-effort attribution
        }
        return "";
    }
}
