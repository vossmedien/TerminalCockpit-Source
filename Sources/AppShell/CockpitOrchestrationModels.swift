import CoreDomain
import Foundation

extension CockpitRootView {
    func synchronizeOrchestratedModels() {
        guard isPrimaryWindow, didBootstrapWorkspace, let orchestration else { return }
        var changed = false
        // Assessment snapshots describe the last coordinator review and can predate an account
        // or native model switch. Only the current live connection owns model presentation.
        for snapshot in orchestration.liveSnapshots.values {
            let identity = snapshot.identity
            // CLI models are reconciled from their rollout with a process fence, never from a cached context.
            guard let context = orchestration.currentContext(forSession: identity.sessionID),
                  context.identity == identity, !context.usesTerminalInput,
                  let selection = snapshot.configuredModel,
                  let session = windowRegistry.hotSession(for: identity.sessionID),
                  session.accountID == identity.accountID,
                  session.threadID == identity.threadID else { continue }
            let model = selection.model
            let effort = selection.reasoningEffort ?? "Standard"
            guard session.model != model || session.reasoning != effort else { continue }
            let updated = session.withConfiguredModel(model, reasoning: effort)
            replaceWorkspaceSession(updated)
            runtimeStore.runtime(for: session.id)?.updateDescriptor(updated)
            changed = true
        }
        if changed {
            Task { await persistSessionsAndTiles() }
        }
    }
}

extension WorkspaceSession {
    func withConfiguredModel(_ model: String, reasoning: String) -> WorkspaceSession {
        WorkspaceSession(
            id: id, threadID: threadID, projectID: projectID, accountID: accountID, historyAccountID: historyAccountID,
            project: project, session: session, account: account,
            model: model, reasoning: reasoning, permissions: permissions, memory: memory,
            computerUsePolicy: computerUsePolicy, path: path, activity: activity,
            instructions: instructions, transcript: transcript, updatedAt: Date(),
            restoration: restoration, handoffOrigin: handoffOrigin, provider: provider,
        )
    }
}
