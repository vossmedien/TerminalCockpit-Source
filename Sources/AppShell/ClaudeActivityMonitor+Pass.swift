import CoreDomain
import Foundation

extension CockpitRootView {
    func refreshClaudeActivity() async {
        let targets = claudeActivityTargets()
        // The check after the reads compares bindings only; it needs no screen text.
        await ClaudeActivityMonitor.shared.refresh(targets, current: { claudeActivityTargets(readsScreen: false) })
        await SessionChecklistMonitor.shared.refreshClaude(targets)
        CockpitGoalAchievements.announce(ClaudeActivityMonitor.shared.attention) { id in
            workspaceSessions.session(id)?.project
        }
        announceFinishedChecklists()
        announceReplyFlags()
        await flagSelfImplementingLeads()
        await refreshLeadCompactionStates()
        await followClaudeConversations()
        confirmClaudeTrustInProjects()
        confirmAntigravityTrustInWorktrees()
        // A tile that lost the Cockpit's MCP server gets it back, also under the launch hold (TC#52).
        CockpitQuestionLoop.runDetached("claude-tools-reconnect") { await reconnectCockpitTools() }
        // Under the launch hold nothing types into a tile by itself, also not into one the user opened;
        // only the brief of a worker the user's own board "Starten" click started in this run.
        guard !recoveryDecisionGate.holdsAutomaticWork else {
            let clicked = CockpitUserStartedDelegations.workerSessions()
            guard !clicked.isEmpty else { return }
            CockpitQuestionLoop.runDetached("claude-delivery") { await deliverPendingClaudeMessages(only: clicked) }
            return
        }
        // Typing into Claude can take a minute per message: its own slot, so the sidebar never waits.
        CockpitQuestionLoop.runDetached("claude-delivery") {
            await deliverPendingClaudeMessages()
            await endAcceptedWorkerGoals()
            await pauseLoopingClaudeGoals()
            await driveClaudeGoals()
            await nudgeStalledClaudeGoals()
            await endLeadRoleGoals()
        }
    }

    /// The running Claude tiles as bound now; the footer's screen text is read only after new output (TC#80),
    /// a process start once per PID (TC#81). The pass with the screen keeps the starts of its PIDs only.
    private func claudeActivityTargets(readsScreen: Bool = true) -> [ClaudeActivityMonitor.Target] {
        var pids = Set<Int32>()
        let sessions = workspaceSessions
        // By index: a pass over every tile copied each one, Claude or not (TC#81 E5f).
        let targets = sessions.indices.compactMap { index -> ClaudeActivityMonitor.Target? in
            guard sessions[index].isClaudeSession,
                  let lifecycle = runtimeStore.runtime(for: sessions[index].id)?.lifecycle, lifecycle.isRunning,
                  let id = sessions[index].threadID.flatMap(UUID.init(uuidString:))
            else { return nil }
            let session = sessions[index]
            let pid = lifecycle.processIdentifier
            if let pid {
                pids.insert(pid)
            }
            return .init(
                sessionID: session.id, transcriptID: id, directory: URL(fileURLWithPath: session.path),
                configurationDirectory: ClaudeAccountsController.shared.configurationDirectory(for: session.accountID),
                processStart: pid.flatMap { CockpitProcessAncestryStarts.startDate(of: $0) },
                project: session.project,
                screen: readsScreen
                    ? CodexScreenActivity.shared.footerScreenText(for: session.id, lifecycle: lifecycle) : "",
                accountID: session.accountID,
                billsPerUse: accountBillsPerUse(session.accountID),
            )
        }
        if readsScreen {
            CockpitProcessAncestryStarts.retain(pids)
        }
        return targets
    }
}
