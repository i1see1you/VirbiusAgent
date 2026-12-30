package io.virbius.engine.auth;

import com.fasterxml.jackson.databind.ObjectMapper;
import jakarta.annotation.PostConstruct;
import java.time.Duration;
import java.time.Instant;
import java.util.HashMap;
import java.util.Map;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;
import redis.clients.jedis.Jedis;
import redis.clients.jedis.JedisPool;

/**
 * Engine-side MVP kill-switch state cache.
 *
 * <p>Polls the Control-published Redis hash every 2s. The hash is a full
 * snapshot; released rows are tombstones, so an older kill value can never win
 * over a newer release. A cold-start node without a fresh {@code reconciled_at}
 * heartbeat fails closed (blocks all kill-managed evaluate calls) instead of
 * treating an empty cache as "no agents are stopped". Once initialised, a
 * transient Redis outage keeps the last good snapshot.
 */
@Component
public class AgentKillSwitchCache {

    private static final Logger log = LoggerFactory.getLogger(AgentKillSwitchCache.class);
    private static final ObjectMapper JSON = new ObjectMapper();

    public record KillState(
            String tenantId, String appId, String status, long version, String stopId) {}

    public record KillDecision(boolean blocked, boolean unavailable, String stopId, String reason) {
        public static KillDecision allow() {
            return new KillDecision(false, false, null, null);
        }
    }

    private final JedisPool jedisPool;
    private final boolean enabled;
    private final String statesKey;
    private final String metaKey;
    private final long maxAgeSeconds;

    /** Immutable snapshot; replaced wholesale so readers never see a half-sync. */
    private volatile Map<String, KillState> states = Map.of();
    private volatile boolean initialised = false;
    private volatile Instant lastSync;
    private volatile String lastError;

    public AgentKillSwitchCache(
            JedisPool jedisPool,
            @Value("${virbius.kill-switch.enabled:true}") boolean enabled,
            @Value("${virbius.kill-switch.states-redis-key:virbius:agent-kill:states}") String statesKey,
            @Value("${virbius.kill-switch.meta-redis-key:virbius:agent-kill:meta}") String metaKey,
            @Value("${virbius.kill-switch.meta-max-age-seconds:60}") long maxAgeSeconds) {
        this.jedisPool = jedisPool;
        this.enabled = enabled;
        this.statesKey = statesKey;
        this.metaKey = metaKey;
        this.maxAgeSeconds = maxAgeSeconds;
    }

    @PostConstruct
    void init() {
        if (!enabled) {
            log.info("agent kill switch disabled by config");
            return;
        }
        refresh();
    }

    @Scheduled(fixedDelayString = "${virbius.kill-switch.poll-interval-ms:2000}")
    public void refresh() {
        if (!enabled) {
            return;
        }
        if (jedisPool == null) {
            setError("redis pool not configured");
            return;
        }
        try (Jedis jedis = jedisPool.getResource()) {
            String metaRaw = jedis.get(metaKey);
            if (!freshMeta(metaRaw)) {
                setError("kill-switch meta missing or stale");
                return;
            }
            Map<String, String> rawStates = jedis.hgetAll(statesKey);
            Map<String, KillState> next = new HashMap<>();
            if (rawStates != null) {
                for (String raw : rawStates.values()) {
                    KillState state = parseState(raw);
                    if (state != null) {
                        next.put(key(state.tenantId(), state.appId()), state);
                    }
                }
            }
            states = Map.copyOf(next);
            initialised = true;
            lastSync = Instant.now();
            lastError = null;
        } catch (Exception e) {
            setError(e.getMessage() != null ? e.getMessage() : e.getClass().getSimpleName());
        }
    }

    /** Decide whether a new call for this verified Agent must be blocked. */
    public KillDecision check(String tenantId, String appId) {
        if (!enabled) {
            return KillDecision.allow();
        }
        if (!initialised) {
            return new KillDecision(true, true, null, "kill_switch_state_unavailable");
        }
        if (tenantId == null || appId == null) {
            return KillDecision.allow();
        }
        Map<String, KillState> snapshot = states;
        KillState state = snapshot.get(key(tenantId, appId));
        if (state != null && "active".equals(state.status())) {
            return new KillDecision(true, false, state.stopId(), "agent_killed");
        }
        return KillDecision.allow();
    }

    /**
     * Apply a parsed snapshot without Redis (used by tests). Production uses
     * {@link #refresh()} only after the meta heartbeat is verified.
     */
    public void applySnapshot(Map<String, KillState> snapshot, boolean ready) {
        states = snapshot != null ? Map.copyOf(snapshot) : Map.of();
        initialised = ready;
        if (ready) {
            lastSync = Instant.now();
        }
    }

    public boolean isEnabled() {
        return enabled;
    }

    public boolean isInitialised() {
        return initialised;
    }

    public int stateCount() {
        return states.size();
    }

    public String lastError() {
        return lastError;
    }

    public Instant lastSync() {
        return lastSync;
    }

    private boolean freshMeta(String raw) {
        if (raw == null || raw.isBlank()) {
            return false;
        }
        try {
            Map<?, ?> map = JSON.readValue(raw, Map.class);
            Object reconciled = map.get("reconciled_at");
            if (reconciled == null) {
                return false;
            }
            Instant at = Instant.parse(reconciled.toString());
            return Duration.between(at, Instant.now()).abs().getSeconds() <= maxAgeSeconds;
        } catch (Exception e) {
            return false;
        }
    }

    @SuppressWarnings("unchecked")
    private static KillState parseState(String raw) {
        try {
            Map<String, Object> map = JSON.readValue(raw, Map.class);
            String tenant = str(map.get("tenant_id"));
            String app = str(map.get("app_id"));
            String status = str(map.get("status"));
            if (tenant.isBlank() || app.isBlank() || status.isBlank()) {
                return null;
            }
            long version = map.get("version") instanceof Number n ? n.longValue() : 0L;
            return new KillState(tenant, app, status, version, str(map.get("stop_id")));
        } catch (Exception e) {
            return null;
        }
    }

    private void setError(String message) {
        if (!message.equals(lastError)) {
            lastError = message;
            if (initialised) {
                log.warn("agent kill-switch refresh failed (keeping last snapshot): {}", message);
            } else {
                log.warn("agent kill-switch not initialised (fail-closed): {}", message);
            }
        }
    }

    private static String key(String tenantId, String appId) {
        return tenantId + "|" + appId;
    }

    private static String str(Object o) {
        return o == null ? "" : o.toString();
    }
}
