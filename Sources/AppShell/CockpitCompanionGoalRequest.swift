import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    static func companionChatInput(_ action: OrchestratorAction) throws -> String {
        let value = action.kind == .setGoal ? action.goal : action.text
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NativeControlError("Nachricht oder Goal fehlt.")
        }
        return action.kind == .setGoal ? workerFirstMessage("", goal: value) : value
    }

    /// Preserve existing goals; the native create_goal tool also rejects concurrent unfinished goals.
    func validateCompanionGoalRequest(
        _ action: OrchestratorAction, target: WorkspaceSession, execution: CockpitCompanionExecution,
    ) async throws {
        guard action.kind == .setGoal else { return }
        try execution.require()
        guard !target.isClaudeSession else {
            throw NativeControlError("Der Claude-Goalpfad benötigt noch die gebundene iPhone-Steuerfreigabe.")
        }
        guard let commands = sessionCommands, let threadID = target.threadID else {
            throw NativeControlError("Natives Goal noch nicht lesbar; kein Zielauftrag gesendet.")
        }
        guard !NativeInstructionJournal.shared.records.values.contains(where: {
            $0.receipt.target.sessionID == target.id && $0.receipt.launchPlan?.requestedGoalDigest != nil
                && [.waiting, .sending, .submitted, .unknown, .accepted].contains($0.receipt.phase)
        }) else {
            throw NativeControlError("Das Worker-Goal gehört zum Initialbrief; keine zweite Initialisierung.")
        }
        let existing = try await commands.readThreadGoal(accountID: target.accountID, threadID: threadID)
        try execution.require()
        guard existing == nil else {
            throw NativeControlError("Goal vorhanden; für einen neuen Handoff eine neue Sitzung starten.")
        }
    }
}
