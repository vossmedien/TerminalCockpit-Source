import AutomationDomain
import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitRootView {
    func scheduleControlAuthorization(_ request: ScheduleControlRequest, action: ScheduledAction?, mutation: Bool)
        async throws -> (@Sendable () throws -> Void) {
        try await requireCurrentScheduleCoordinator(request)
        try requireScheduleControlScope(request, action: action, mutation: mutation)
        let executes = ["create", "enable", "run_once"].contains(request.operation)
            || (request.operation == "update" && action?.authority.requestID == UUID(uuidString: request.id))
        if executes, let action {
            try await requireScheduledSessionContext(action, mandatory: true)
        }
        try await requireCurrentScheduleCoordinator(request)
        let permit = mutation ? try CockpitGlobalStopPolicy.shared.requireWorkAllowed() : nil
        let storage: (@Sendable () throws -> Void)? = mutation
            ? CockpitGlobalStopPolicy.shared.storageAuthorization(permit) : nil
        let check: @MainActor @Sendable () throws -> Void = {
            try requireScheduleControlScope(request, action: action, mutation: mutation)
        }
        return {
            try storage?()
            if Thread.isMainThread {
                try MainActor.assumeIsolated { try check() }
            } else {
                try DispatchQueue.main.sync { try MainActor.assumeIsolated { try check() } }
            }
        }
    }

    private func requireScheduleControlScope(
        _ request: ScheduleControlRequest,
        action: ScheduledAction?,
        mutation: Bool,
    )
        throws {
        let (source, lead, orchestrator) = try scheduleControlSource(request, mutation: mutation)
        guard let action else { return }
        try requireScheduleControlTarget(
            action.target, context: action.sessionContext, source: source, lead: lead,
            orchestrator: orchestrator, mutation: scheduleControlNeedsLiveTarget(request, action: action),
        )
        if mutation {
            guard !CockpitStopScope.pauses(action.target, latch: .shared),
                  action.execution.accountID.map({ CockpitAccountWorkReserve.shared.blocked[$0] == nil }) ?? true
            else { throw ScheduleControlError.denied }
        }
    }

    private func scheduleControlNeedsLiveTarget(_ request: ScheduleControlRequest, action: ScheduledAction) -> Bool {
        ["create", "enable", "run_once"].contains(request.operation)
            || (request.operation == "update" && action.authority.requestID == UUID(uuidString: request.id))
    }

    func scheduleControlSource(_ request: ScheduleControlRequest, mutation: Bool) throws
        -> (WorkspaceSession?, ProjectLeadBinding?, Bool) {
        let caller = request.caller
        guard isPrimaryWindow, didBootstrapWorkspace, !CockpitRunningSessionMemory.isTerminating else {
            throw ScheduleControlError.denied
        }
        if case let .coordinator(binding, access) = caller {
            try requireScheduleCoordinatorScope(binding, access: access, mutation: mutation)
            return (nil, nil, true)
        }
        if case .external = caller {
            // The steering tools' one gate: setting and a proof under the current token, read now.
            guard try CockpitControlGate.admit(request) == .asOperator else { throw ScheduleControlError.denied }
            if mutation {
                _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
            }
            return (nil, nil, true)
        }
        guard case .session = caller,
              let source = workspaceSessions
              .first(where: { $0.id.rawValue.uuidString.lowercased() == caller.sessionID }),
              source.accountID.rawValue.uuidString.lowercased() == caller.accountID,
              source.threadID == caller.threadID, source.path == caller.cwd else { throw ScheduleControlError.denied }
        let settings = orchestration?.state.settings
        let lead = settings?.projectLeads?.first {
            $0.sessionID == source.id && $0.projectID == source.projectID
                && $0.accountID == source.accountID && $0.threadID == source.threadID
        }
        if mutation {
            _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
            guard !scopeStopped(source), CockpitAccountWorkReserve.shared.blocked[source.accountID] == nil else {
                throw ScheduleControlError.denied
            }
        }
        return (source, lead, false)
    }

    func requireScheduleControlTarget(
        _ target: ScheduledTarget,
        context: ScheduledSessionContext?,
        source: WorkspaceSession?,
        lead: ProjectLeadBinding?,
        orchestrator: Bool,
        mutation: Bool,
    ) throws {
        switch target {
        case let .session(target):
            guard orchestrator || target.sessionID == source?.id || lead?.projectID == target.projectID else {
                throw ScheduleControlError.denied
            }
            if mutation {
                guard let current = workspaceSessions.first(where: { $0.id == target.sessionID }),
                      current.projectID == target.projectID, current.accountID == target.accountID,
                      current.threadID == target.threadID,
                      automationProvider(for: current.accountID) == target.provider,
                      context.map({ $0.workingDirectory == current.path }) ?? true,
                      !scopeStopped(current), CockpitAccountWorkReserve.shared.blocked[target.accountID] == nil
                else { throw ScheduleControlError.denied }
            }
        case let .project(project):
            guard orchestrator || lead?.projectID == project else { throw ScheduleControlError.denied }
        case let .orchestrator(project):
            guard orchestrator || (project != nil && lead?.projectID == project) else {
                throw ScheduleControlError.denied
            }
        }
    }
}
