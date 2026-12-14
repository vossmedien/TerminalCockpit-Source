import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    static func hasMatchingFixedModel(_ session: WorkspaceSession, tasks: [OrchestrationTask]) -> Bool {
        tasks.contains { task in
            guard !task.isArchived, task.modelStrategy.kind == .fixed,
                  task.responsibleSession.map({ OrchestrationCurrentSession.matches($0, session) }) == true,
                  let selection = task.modelStrategy.selection else { return false }
            return selection.effectiveProvider == (session.isClaudeSession ? .claudeCode : .codex)
                && selection.model == session.model && selection.reasoningEffort == session.reasoning
        }
    }

    /// Admit only our synchronous task-policy increment; foreign changes keep the binding stale.
    static func accountForBulkModelChoice(
        _ binding: inout OrchestrationSettings?, current: OrchestrationSettings?,
    ) {
        if current == binding {
            binding?.policy.version += 1
        }
    }

    /// An explicit model choice remains a user choice even when its values were already set.
    func rememberBulkModelChoice(
        _ session: WorkspaceSession, changes: BulkRuntimeControlRequest,
        policyVersionWillChange: () -> Void,
    ) async {
        guard changes.recordsManualModelChoice,
              changes.provider != nil || changes.model != nil || changes.reasoningEffort != nil else { return }
        rememberNativeControlSelection(session)
        guard let orchestration, let task = orchestration.state.tasks.first(where: {
            !$0.isArchived && $0.responsibleSession.map { OrchestrationCurrentSession.matches($0, session) } == true
        }) else { return }
        let strategy = OrchestrationModelStrategy(kind: .fixed, selection: .init(
            model: session.model, reasoningEffort: session.reasoning,
            provider: session.isClaudeSession ? .claudeCode : .codex,
        ))
        guard task.modelStrategy != strategy else { return }
        // Parallel tiles of a batch account their policy writes one at a time on the shared binding.
        await CockpitRuntimeSwitchQueue.withModelChoice {
            policyVersionWillChange()
            await orchestration.setModelStrategy(strategy, taskID: task.id)
        }
    }
}
