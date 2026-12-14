import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation

@MainActor
extension ClaudeStartGoal {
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
