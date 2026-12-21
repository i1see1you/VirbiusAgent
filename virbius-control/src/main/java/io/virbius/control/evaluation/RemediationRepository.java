package io.virbius.control.evaluation;

import java.util.List;

/** 一键处置当前状态台账；历史操作细节仍由审计事件保留。 */
public interface RemediationRepository {

    record Row(String remediationId, String tenantId, String reportId, String riskId,
               String checkId, String planId, String actionType, String appId, String appIdSource,
               String targetId, String applyStatus, String rolloutState, String dispatchStatus,
               String payloadHash, String error, String requestedBy,
               String createdAt, String updatedAt) {
    }

    void upsert(Row row);

    List<Row> list(String tenantId, String reportId);
}
