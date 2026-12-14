import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation

/// The goal of a Claude process the Cockpit starts goes in as its start argument, never typed (TC#211,
/// #284; ADR 0027 „Ziele neuer Prozesse und Rückfall“). Only a running process without it gets the
/// command typed, as the marked fallback (`ClaudeGoalFallback`).
@MainActor
extension ClaudeStartGoal {
    /// A new worker's goal from its waiting brief (TC#211); a resumed process's stored, open goal (#284).
    static func initialPrompt(
        _ request: ClaudeSessionLaunchRequest, tileID: SessionID?, fresh: Bool, worker: Bool,
    ) async -> String? {
        guard let tileID else { return nil }
        if fresh, worker, let goal = goal(for: tileID) {
            return CockpitClaudeGoals.command(for: goal)
        }
        guard case let .resume(conversation) = request.start else { return nil }
        return await resumeGoal(
            for: tileID, conversation: conversation, directory: request.workingDirectory,
            configurationDirectory: request.configurationDirectory,
        ).map(CockpitClaudeGoals.command(for:))
    }

    /// A resumed process of a tile with a stored, open goal carries it as its start argument as well (#284;
    /// probe 6.12.2026, Claude Code 2.1.337: `--resume <id> -- '/goal …'` answers "Goal set", the input stays
    /// empty). So do an app restart, a wake, a runtime switch and the stand-in of a worker on the other Mac,
    /// whose command line then ends with the goal too. A held goal, a goal-free role and a first message still
    /// to be typed (the goal follows it) keep it back; a goal the transcript shows met or cleared is left to
    /// the driver, which drops it.
    static func resumeGoal(
        for tile: SessionID, conversation: UUID, directory: URL, configurationDirectory: URL?,
        defaults: UserDefaults = .cockpit,
    ) async -> String? {
        guard let goal = CockpitClaudeGoals.goal(for: tile, defaults: defaults), !CockpitGoalFreeRoles.refuses(tile),
              CockpitClaudeGoalWaits.wait(for: tile) == nil,
              CockpitClaudeFirstMessages.all()[tile.rawValue.uuidString] == nil else { return nil }
        let transcript = await Task.detached(priority: .utility) {
            ClaudeTranscript.read(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configurationDirectory,
                tailBytes: 300_000,
            )
        }.value
        if let transcript, CockpitClaudeGoals.isFinished(goal, transcript: transcript, conversation: conversation) {
            return nil
        }
        return goal
    }
}

/// Typing `/goal` into a running process that was not started with it is the one marked fallback left
/// (ADR 0027, lead decision #284, 6.12.2026): Claude Code has no flag, setting, hook or channel message
/// that sets a goal in a running process. It goes in only at a quiet tile with an empty input, is logged
/// with this reason, and the requester hears of it once per conversation and app run.
enum ClaudeGoalFallback {
    static let reason = "laufender Prozess, kein Startargument möglich"
    @MainActor static var told: Set<UUID> = []

    /// To the delegation's requester, or without a delegation (manual start, plan, package) to the chat.
    static func notice(_ delegation: String?, tile: String) -> String {
        let subject = delegation.map { "Auftrag \($0)" } ?? "Kachel „\(tile)“"
        return "[Cockpit] \(subject): Das Ziel der Kachel wurde als markierter Rückfall in die Eingabe getippt "
            + "(\(reason)). Ein neuer Prozess der Kachel bekommt es als Startargument."
    }
}

extension CockpitRootView {
    func noteTypedGoalFallback(_ session: WorkspaceSession, conversation: UUID) async {
        guard ClaudeGoalFallback.told.insert(conversation).inserted else { return }
        let record = NativeInstructionJournal.shared.records.values.first {
            $0.receipt.target.sessionID == session.id && $0.receipt.launchPlan != nil
        }
        let delegation = record.flatMap(FirstBriefHolds.delegationID)
        let notice = ClaudeGoalFallback.notice(delegation, tile: "\(session.project) · \(session.session)")
        if let delegation, let receipt = DelegationInbox.standard.externalReceipt(id: delegation) {
            await notifyDelegationOwner(receipt, notice)
        } else {
            await orchestration?.noteInChat(notice)
        }
    }
}
