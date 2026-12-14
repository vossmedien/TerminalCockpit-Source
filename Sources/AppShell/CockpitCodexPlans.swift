import AppKit
import CoreDomain
import Foundation
import UsageFeature

extension CockpitRootView {
    /// Codex keeps its plan in the rollout; the running Codex and DeepSeek sessions show it like
    /// Claude's task list.
    func refreshCodexPlans() async {
        guard SessionChecklistSetting.isOn else {
            SessionChecklistMonitor.shared.mirrorPlans([:])
            return
        }
        var plans: [SessionID: SessionChecklist] = [:]
        for session in workspaceSessions where !session.isClaudeSession {
            guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
                  let threadID = session.threadID,
                  let account = accountController.accounts.first(where: { $0.id == session.accountID })
            else { continue }
            let provider: RuntimeProviderID = account.usageProvider == .deepseek ? .deepSeek : .codex
            plans[session.id] = await CodexPlanReader.shared.plan(
                threadID: threadID, codexHome: account.location.codexHome, provider: provider,
            )
        }
        SessionChecklistMonitor.shared.mirrorPlans(plans)
        announceFinishedChecklists()
    }

    func announceFinishedChecklists() {
        SessionChecklistNotices.announceFinished(
            SessionChecklistMonitor.shared.takeFinished(),
            project: { id in workspaceSessions.first { $0.id == id }?.project },
            inFront: isInFront,
        )
    }

    /// The user looks at this session on the Mac right now: the iPhone need not ring for it.
    func isInFront(_ sessionID: SessionID) -> Bool {
        NSApp.isActive && focusedSessionID == sessionID.rawValue
    }
}
