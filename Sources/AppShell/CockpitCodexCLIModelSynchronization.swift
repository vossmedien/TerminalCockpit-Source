import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature
import SessionFeature
import UsageFeature

extension CockpitRootView {
    func codexRuntimeInfo(for session: WorkspaceSession, fallback: SessionRuntimeInfo) async -> SessionRuntimeInfo {
        var info = fallback
        guard let threadID = session.threadID, let runtime = runtimeStore.runtime(for: session.id),
              runtime.lifecycle.isRunning, let pid = runtime.lifecycle.processIdentifier,
              let processStart = ProcessAncestry.startDate(of: pid), let identifier = codexCLIIdentifier(session.id),
              let account = accountController.accounts.first(where: { $0.id == session.accountID }),
              let history = accountController.accounts.first(where: { $0.id == session.effectiveHistoryAccountID })
        else { return info }
        info.fast = SessionSpeedStore.isOn(.fast, for: threadID)
        info.confirmedFast = nil
        let binding = CodexCLIModelBinding(
            historyAccountID: session.effectiveHistoryAccountID,
            home: history.location.codexHome.standardizedFileURL,
            authenticationHome: account.location.codexHome.standardizedFileURL,
            pid: pid, processStart: processStart, identifier: identifier,
        )
        let context = orchestration?.currentContext(forSession: session.id)
        guard codexModelSourceMatches(session, runtime: runtime, binding: binding, context: context),
              let live = await CodexCLIModelReaders.reader(for: binding.home).runtime(
                  threadID: threadID, codexHome: binding.home,
              ), live.wasObserved(since: processStart),
              codexModelSourceMatches(session, runtime: runtime, binding: binding, context: context)
        else { return info }
        guard let accepted = await synchronizeCodexCLIModel(
            live, session: session, runtime: runtime, binding: binding, context: context,
        ), codexModelSourceMatches(accepted.session, runtime: runtime, binding: binding, context: accepted.context)
        else { return info }
        let fast = live.confirmedFast(since: processStart)
        return SessionRuntimeInfo(
            model: modelTitle(live.model, accountID: session.accountID), effort: live.effort,
            fast: fast ?? info.fast, confirmedFast: fast,
            isLive: true,
        )
    }

    private func synchronizeCodexCLIModel(
        _ live: CodexRuntimeReader.Runtime, session: WorkspaceSession, runtime: WorkspaceSessionRuntime,
        binding: CodexCLIModelBinding, context: OrchestrationSessionContext?,
    ) async -> (session: WorkspaceSession, context: OrchestrationSessionContext?)? {
        guard codexModelSourceMatches(session, runtime: runtime, binding: binding, context: context) else { return nil }
        guard isPrimaryWindow, didBootstrapWorkspace, let controller = orchestration,
              let context, context.usesTerminalInput, context.identity.runtimeIdentifier == binding.identifier,
              context.identity.accountID == session.accountID, context.identity.threadID == session.threadID,
              context.identity.sessionID == session.id, !live.model.isEmpty else { return (session, context) }
        let effort = live.effort ?? "Standard"
        let selection = OrchestrationModelSelection(
            model: live.model, reasoningEffort: effort, provider: context.model?.provider ?? .codex,
        )
        let workers = CodexCLIOrchestrationWorkers.shared
        guard let updated = await workers.synchronizeModel(selection, for: context) else { return nil }
        guard codexModelSourceMatches(session, runtime: runtime, binding: binding, context: context),
              orchestration === controller,
              let current = workspaceSessions.first(where: { $0.id == session.id }) else {
            await workers.rollbackModelUpdate(updated, restoring: controller.currentContext(forSession: session.id))
            return nil
        }
        controller.setContext(updated)
        guard current.model != live.model || current.reasoning != effort
            || context.model?.model != live.model || (context.model?.reasoningEffort ?? "Standard") != effort
        else { return (current, updated) }
        let replacement = current.withConfiguredModel(live.model, reasoning: effort)
        replaceWorkspaceSession(replacement)
        runtime.updateDescriptor(replacement)
        await controller.recordModelSelection(updated, recordsManualChoice: true)
        guard orchestration === controller,
              codexModelSourceMatches(replacement, runtime: runtime, binding: binding, context: updated)
        else { return nil }
        _ = await persistSessionsAndTiles()
        guard orchestration === controller,
              codexModelSourceMatches(replacement, runtime: runtime, binding: binding, context: updated)
        else { return nil }
        return (replacement, updated)
    }

    /// A delayed read cannot update a different account, writer, or newer Cockpit choice.
    private func codexModelSourceMatches(
        _ session: WorkspaceSession, runtime: WorkspaceSessionRuntime, binding: CodexCLIModelBinding,
        context: OrchestrationSessionContext?,
    ) -> Bool {
        guard !Task.isCancelled, runtimeStore.runtime(for: session.id) === runtime, runtime.lifecycle.isRunning,
              runtime.accountID == session.accountID, runtime.threadID == session.threadID,
              runtime.lifecycle.processIdentifier == binding.pid,
              ProcessAncestry.startDate(of: binding.pid) == binding.processStart,
              codexCLIIdentifier(session.id) == binding.identifier,
              let current = workspaceSessions.first(where: { $0.id == session.id }),
              current.accountID == session.accountID, current.threadID == session.threadID,
              current.effectiveHistoryAccountID == binding.historyAccountID,
              session.effectiveHistoryAccountID == binding.historyAccountID,
              current.model == session.model, current.reasoning == session.reasoning,
              current.path == session.path, current.permissions == session.permissions,
              accountController.accounts.first(where: { $0.id == session.accountID })?
              .location.codexHome.standardizedFileURL == binding.authenticationHome,
              accountController.accounts.first(where: { $0.id == binding.historyAccountID })?
              .location.codexHome.standardizedFileURL == binding.home,
              orchestration?.currentContext(forSession: session.id) == context else { return false }
        return true
    }
}

/// Authentication stays on the target account; model evidence belongs to its retained writer.
private struct CodexCLIModelBinding {
    let historyAccountID: AccountID
    let home: URL
    let authenticationHome: URL
    let pid: Int32
    let processStart: Date
    let identifier: String
}

/// The rollout reader caches by thread ID; separate homes must never share that cache.
@MainActor
private enum CodexCLIModelReaders {
    private static var readers: [URL: CodexRuntimeReader] = [:]

    static func reader(for home: URL) -> CodexRuntimeReader {
        let key = home.standardizedFileURL
        if let reader = readers[key] {
            return reader
        }
        let reader = CodexRuntimeReader()
        readers[key] = reader
        return reader
    }
}
