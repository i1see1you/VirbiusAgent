package io.virbius.control.domain;

import java.time.Instant;

/** Current kill-switch state for one logical Agent (tenant_id + app_id). */
public record AgentKillState(
        String tenantId,
        String appId,
        String status,
        long version,
        String stopId,
        String reason,
        String operatorId,
        Instant updatedAt) {

    public static final String STATUS_ACTIVE = "active";
    public static final String STATUS_RELEASED = "released";

    public boolean active() {
        return STATUS_ACTIVE.equals(status);
    }
}
