import ClaudeCLIAdapter
import Foundation
import UsageFeature

/// What a session may still use of its account, 0…100: the tightest window that holds it.
/// Every window is its own limit; none is added to or averaged with another (19.10.2026).
enum CockpitQuota {
    /// Claude's five-hour window and week hold every model; a model with a week of its own
    /// ("Current week (Fable)") is held by that week too. Its name is matched inside the session's
    /// model, ignoring case, so "Fable" holds "claude-fable-5" but not "Opus 5.5".
    static func claudeRemaining(
        fiveHour: Double?, sevenDay: Double?, modelWeeks: [String: Double], model: String,
    ) -> Double? {
        let own = modelWeeks.filter { !$0.key.isEmpty && model.localizedCaseInsensitiveContains($0.key) }.values
        return ([fiveHour, sevenDay].compactMap(\.self) + own).min()
    }

    /// The single Claude reading behind sidebar, canvas, reserves, failover and allocation: windows
    /// whose reset has passed are left out until Claude reports again. `model` "" is the account
    /// itself (plan windows only).
    static func claudeRemaining(_ usage: ClaudeUsageSnapshot?, model: String, now: Date) -> Double? {
        func current(_ window: ClaudeUsageSnapshot.Window?) -> Double? {
            window.flatMap { $0.applies(at: now) ? $0.remainingPercent : nil }
        }
        return claudeRemaining(
            fiveHour: current(usage?.fiveHour), sevenDay: current(usage?.sevenDay),
            modelWeeks: usage?.modelWeeks.compactMapValues(current) ?? [:], model: model,
        )
    }

    /// The reading that admits automatic work on a Claude account before its model is chosen: the plan's
    /// windows, and any model week used up before its reset holds the whole account, since the worker may
    /// run that model (TC#247). A partly used model week still holds only its model; after its reset it is
    /// unknown like every window. The account's number elsewhere stays `claudeRemaining(model: "")`.
    static func claudeAutomaticRemaining(_ usage: ClaudeUsageSnapshot?, now: Date) -> Double? {
        let exhaustedModelWeek = usage?.modelWeeks.values
            .contains { $0.applies(at: now) && $0.remainingPercent <= 0 } == true
        return exhaustedModelWeek ? 0 : claudeRemaining(usage, model: "", now: now)
    }
}

extension CockpitRootView {
    /// The account's tightest window; Claude accounts report theirs through the usage bridge.
    func canvasQuota(_ session: WorkspaceSession) -> Double? {
        let now = Date()
        if session.isClaudeSession {
            return CockpitQuota.claudeRemaining(
                CockpitUsageBridge.shared.claude[session.accountID.rawValue.uuidString],
                // The running CLI's model: a switch with /model moves the session to another week.
                model: SessionRuntimeMonitor.shared.info(for: session.id)?.model ?? session.model, now: now,
            )
        }
        return usageController.state(for: session.accountID)?.snapshot?.remainingPercent(at: now)
    }
}
