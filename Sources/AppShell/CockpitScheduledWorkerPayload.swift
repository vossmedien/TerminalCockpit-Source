import AutomationDomain
import CoreDomain
import Foundation

/// Workers use the existing provider goal contract and instruction ledger.
@MainActor
enum CockpitScheduledWorkerPayload {
    enum WorkerKind: Equatable { case scheduled, autonomous }

    static func goal(for run: ScheduledRun) throws -> String {
        try goal(intentID: run.id, instruction: run.actionSnapshot.instruction)
    }

    static func goal(
        intentID: String, instruction: String, kind: WorkerKind = .scheduled,
    ) throws -> String {
        let goal = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty else { throw NativeInstructionJournal.conflict(at: #fileID, line: #line) }
        // Count scalars, not grapheme clusters, to respect the native 4000-character limit.
        guard goal.unicodeScalars.count > 4000 else { return goal }
        let identity = kind == .scheduled ? "scheduled-worker/v2" : "autonomous-worker/v1"
        let payloadIdentity = kind == .scheduled
            ? "scheduled-worker-instruction/v2" : "autonomous-worker-instruction/v1"
        let label = kind == .scheduled ? "Zeitplanlauf" : "Workerauftrag"
        let digest = CockpitRootView.nativeInstructionPayloadDigest(payloadIdentity: payloadIdentity, text: instruction)
        let bounded = "\(identity)\n\(label): \(intentID)\nAuftragsdigest (SHA-256): \(digest)\n"
            + "Erfülle den vollständigen Auftrag und sämtliche Abnahmekriterien im Erstinput dieser neuen Sitzung. "
            + "Lege konkrete Ergebnis- und Prüfbelege vor und benenne offene Grenzen."
        guard bounded.unicodeScalars.count <= 4000 else { throw NativeInstructionJournal.conflict(
            at: #fileID,
            line: #line,
        ) }
        return bounded
    }

    static func goalDigest(for run: ScheduledRun) throws -> String {
        try goalDigest(goal(for: run))
    }

    static func goalDigest(_ goal: String) -> String {
        CockpitRootView.nativeInstructionPayloadDigest(payloadIdentity: "worker-goal/v1", text: goal)
    }

    /// The scheduled path runs through `queueNativeInstruction`, not the OpenCode start observation:
    /// no goal command follows, so every non-Claude provider keeps its one `create_goal` instruction
    /// (review 10, blocker 3).
    static func scheduledFirstMessage(_ text: String, goal: String, providerIdentifier: String) -> String {
        providerIdentifier == "claude"
            ? text + "\n\nZiel dieser neuen Sitzung:\n" + goal
            : CockpitRootView.workerFirstMessage(text, goal: goal)
    }

    static func instruction(
        _ run: ScheduledRun, workDraft: NativeInstructionWorkDraft?, launchPlan: NativeInstructionLaunchPlan?,
        legacyMail: Bool = false, fenceID: String? = nil,
    ) throws -> CockpitAutomationPayload.Instruction {
        let original = try CockpitAutomationPayload.scheduled(
            run, workDraft: workDraft, legacyMail: legacyMail, fenceID: fenceID,
        )
        guard let launchPlan else {
            guard workDraft == nil else { throw NativeInstructionJournal.conflict(at: #fileID, line: #line) }
            return original
        }
        guard case .project = run.actionSnapshot.target, workDraft != nil,
              launchPlan.handoffID == run.id, launchPlan.parentSessionID == nil,
              try launchPlan.requestedGoalDigest == goalDigest(for: run) else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        let goal = try goal(for: run)
        // This path runs through `queueNativeInstruction`, not the OpenCode start observation: no goal
        // command is sent, so the brief keeps its one `create_goal` instruction (review 10, blocker 3).
        let text = Self.scheduledFirstMessage(
            original.text, goal: goal, providerIdentifier: launchPlan.providerIdentifier,
        )
        return .init(text: text, identity: original.identity)
    }
}
