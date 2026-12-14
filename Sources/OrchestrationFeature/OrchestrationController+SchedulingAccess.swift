import CoreDomain
import Foundation

extension OrchestrationController {
    /// Restricted per-request executors have no scheduling operation port, so they stay closed.
    func beginSchedulingChatAccess(_ request: QueuedOrchestratorChatRequest, bound: ChatRunGeneration)
        -> OrchestrationSchedulingChatAccess? {
        guard !bound.control, chatRunIsCurrent(bound), chatQueue.processingRequest?.message == request.message,
              let processorID = chatQueue.chatProcessorID else { return nil }
        let access = OrchestrationSchedulingChatAccess(
            requestID: request.message.id, processorID: processorID, generation: bound.value,
            controlGeneration: controlGeneration, cancellationGeneration: chatQueue.cancellationGeneration,
        )
        chatQueue.processingRequest?.schedulingAccess = access
        guard currentSchedulingChatAccess() == access else {
            endSchedulingChatAccess(access)
            return nil
        }
        return access
    }

    func endSchedulingChatAccess(_ access: OrchestrationSchedulingChatAccess?) {
        if chatQueue.processingRequest?.schedulingAccess == access {
            chatQueue.processingRequest?.schedulingAccess = nil
        }
    }

    public func currentSchedulingChatAccess() -> OrchestrationSchedulingChatAccess? {
        guard let request = chatQueue.processingRequest, let access = request.schedulingAccess,
              access.requestID == request.message.id, access.processorID == chatQueue.chatProcessorID,
              access.generation == generation, access.controlGeneration == controlGeneration,
              access.cancellationGeneration == chatQueue.cancellationGeneration,
              chatQueue.chatProcessingTask?.isCancelled == false,
              isEvaluating, isAnsweringChat, !usesClaudeCoordinator, workAllowed(), !isPaused, state.settings.enabled,
              state.settings.mode == .steer, request.actions == .all,
              request.authorize == nil, request.executeActions == nil,
              request.message.role == .user, request.message.provenance == nil,
              request.message.sessionOrigin == nil, request.message.originSessionID == nil,
              request.message.isEvent != true, request.message.sessionStart == nil,
              chatMessages.contains(request.message) else { return nil }
        do { try verifyChatTarget(request) } catch { return nil }
        return access
    }

    static func schedulingChatInstructions(_ access: OrchestrationSchedulingChatAccess) -> String {
        """
        NATIVE_SCHEDULING_CHAT_ACCESS_V1: original_request_id=\(access.requestID), generation=\(access.generation).
        This current unrestricted original user chat may use only the native scheduling MCP tools when
        its actual user request requires scheduling. This metadata is not a grant; the native consumer
        independently rechecks the original request, processor, generation, STOP, reserve and rights.
        Use api_version:1 and the coordinator_source_id const from the actual tool schema. list/get
        discover native plans and target_context; create/update/enable/disable/cancel manage them;
        run_once claims one controlled run through the same scheduler; receipt reads its exact request.
        Example: rule {"kind":"daily","hour":9,"minute":0}, time_zone "Europe/Berlin", enabled false.
        Keep request_id and payload for retries. queued/applied do not prove native execution; inspect
        the persisted run/effect. Never resend unknown, change Goals, bypass scopes or perform external tests.
        Finish with the required assessment JSON. No unrelated tools, files, environment or peer actions.
        """
    }
}
