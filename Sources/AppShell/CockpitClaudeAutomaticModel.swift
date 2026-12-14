import CoreDomain
import Foundation
import OrchestrationFeature

/// The coordinator's automatic model choice for a Claude tile: the same switch path as the sheet,
/// without its confirmation, since the task's model strategy is automatic.
@MainActor
enum CockpitClaudeAutomaticModel {
    static var handler: ((SessionID, OrchestrationModelSelection) async throws -> Bool)?

    static func run(_ sessionID: SessionID, _ model: OrchestrationModelSelection) async throws -> Bool {
        guard let handler else { throw OrchestrationError.notManaged }
        return try await handler(sessionID, model)
    }

    /// The switch restarts Claude's process, which ends its background shells and subagents, also
    /// ones not known yet.
    static func mayRestart(_ attention: ClaudeAttention?) -> Bool {
        (attention?.background ?? 0) == 0 && (attention?.subagents ?? 0) == 0 && attention?.dialog == nil
            && attention?.workUnknown != true
    }
}

extension CockpitRootView {
    func installClaudeAutomaticModel() {
        CockpitClaudeAutomaticModel.handler = { sessionID, model in
            try await switchClaudeModelForCoordinator(sessionID, model)
        }
        Task {
            await ClaudeOrchestrationWorkers.shared.setModelSwitcher { sessionID, model in
                try await CockpitClaudeAutomaticModel.run(sessionID, model)
            }
        }
    }

    /// Delivery already waited for an idle turn; the tile resumes its conversation on the new model.
    private func switchClaudeModelForCoordinator(_ sessionID: SessionID, _ model: OrchestrationModelSelection)
        async throws -> Bool {
        guard let session = workspaceSessions.first(where: { $0.id == sessionID }), session.isClaudeSession else {
            throw OrchestrationError.notManaged
        }
        await modelCatalogController.load(accountID: session.accountID)
        guard CockpitClaudeAutomaticModel.mayRestart(ClaudeActivityMonitor.shared.attention[sessionID]) else {
            CockpitOrchestrationLog.logger.notice("model switch deferred in \(session.project, privacy: .public)")
            return false
        }
        let request = runtimeSwitchRequest(for: session)
        let target = try claudeRuntimeTarget(
            account: session.accountID, model: model.model, effort: model.reasoningEffort,
        )
        try await performRuntimeSwitch(
            session, request: request, from: request.runtimeTarget, to: target,
            options: .init(policy: .waitForCompletion),
        )
        return true
    }
}
