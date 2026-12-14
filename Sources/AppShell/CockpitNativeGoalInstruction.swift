import AutomationDomain
import CoreDomain
import Foundation

@MainActor
enum CockpitNativeGoalInstruction {
    static let payloadIdentity = "orchestrator-goal/v1"

    static func payload(_ goal: String, intentID: String) throws -> (text: String, objectiveDigest: String) {
        let original = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty else { throw NativeInstructionJournal.conflict(at: #fileID, line: #line) }
        let digest = CockpitRootView.nativeInstructionPayloadDigest(payloadIdentity: payloadIdentity, text: original)
        let objective = original.unicodeScalars.count <= 4000 ? original
            : "scheduled-orchestrator-goal/v1\nAuftrag: \(intentID)\n"
            + "SHA-256: \(digest)\n"
            + "Erfülle den vollständigen Auftrag samt Abnahmekriterien dieser Eingabe und liefere Prüfbelege."
        let text = "Create-only-Goalauftrag für diese gebundene Sitzung:\n\(original)\n\n"
            + "Prüfe zuerst das vorhandene native Goal. Falls eines existiert, erhalte es einschließlich "
            + "Identität und Verbrauch unverändert und melde den Konflikt. Falls keines existiert, lege "
            + "genau einmal mit create_goal ein eigenes Goal mit folgender vollständiger Zielsetzung an:\n"
            + objective + "\n\nMelde das tatsächliche Ergebnis von create_goal. Ein beobachtetes Goal "
            + "oder eine angenommene Eingabe allein belegt weder seine Erzeugung noch die Aufgabenerfüllung."
        guard objective.unicodeScalars.count <= 4000, text.utf8.count <= NativeInstructionRecord.maximumTextBytes else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        return (text, objectiveDigest(objective))
    }

    static func objectiveDigest(_ objective: String) -> String {
        CockpitRootView.nativeInstructionPayloadDigest(
            payloadIdentity: "orchestrator-goal-objective/v1",
            text: objective.split(whereSeparator: \.isWhitespace).joined(separator: " "),
        )
    }
}

extension CockpitRootView {
    func enqueueScheduledGoalRequest(
        _ goal: String, into session: WorkspaceSession, context: ActionContext,
    ) async throws -> NativeInstructionReceipt {
        guard let run = context.scheduledRun, !session.isClaudeSession, session.threadID?.isEmpty == false else {
            throw NativeControlError("Dieser geplante create-only-Goalpfad braucht einen gebundenen Codex-Thread.")
        }
        let intent = ScheduledOrchestratorInstruction.intentID(for: run, index: context.actionIndex)
        guard !NativeInstructionJournal.shared.records.values.contains(where: {
            $0.receipt.target.sessionID == session.id && $0.receipt.intentID != intent
                && $0.receipt.goalRequest != nil
                && [.waiting, .sending, .submitted, .unknown, .accepted].contains($0.receipt.phase)
        }) else { throw NativeControlError("Ein ursprünglicher Goalstart ist noch offen; keinen zweiten beginnen.") }
        let payload = try CockpitNativeGoalInstruction.payload(goal, intentID: intent)
        let text = SessionInputSender.orchestrator.typed(payload.text, claude: false)
        var receipt = await makeNativeInstructionReceipt(
            intentID: intent, payloadIdentity: CockpitNativeGoalInstruction.payloadIdentity, text: text, into: session,
            authorizationID: run.id, authorizationScope: ScheduledOrchestratorInstruction.authorizationScope,
        )
        receipt.goalRequest = .init(objectiveDigest: payload.objectiveDigest)
        try await context.authorizeEffect?()
        return await enqueueNativeInstruction(receipt, text: text, sender: .orchestrator)
    }

    func nativeGoalCreationReadiness(
        _ receipt: NativeInstructionReceipt, session: WorkspaceSession,
    ) async -> NativeInstructionReadiness {
        guard receipt.goalRequest != nil, receipt.launchPlan == nil, !session.isClaudeSession,
              let commands = sessionCommands, let thread = session.threadID else {
            return .wait("Der ursprüngliche native Goalstart ist noch nicht prüfbar.")
        }
        do {
            guard try await commands.readThreadGoal(accountID: session.accountID, threadID: thread) == nil else {
                return .reject("Ein natives Goal existiert bereits; der Startauftrag ersetzt es nicht.")
            }
        } catch { return .wait("Das ursprüngliche native Goal konnte noch nicht sicher gelesen werden.") }
        return .ready
    }

    func scheduledGoalRequestStatus(_ receipt: NativeInstructionReceipt, session: WorkspaceSession) throws -> String {
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        let reference = receipt.receiptID.uuidString
        switch UserInstructionOutcome(receipt: receipt) {
        case .waitingForFreeInput:
            return "Goalstart für \(label) vorgemerkt; wartet auf freie Eingabe. Beleg: \(reference)."
        case .awaitingAcceptance:
            return "Goalstart für \(label) wird zugestellt; native Annahme offen. Beleg: \(reference)."
        case .delivered:
            return "Goalauftrag für \(label) nativ angenommen; Erzeugungsbeleg noch offen. Beleg: \(reference)."
        case let .deliveryUnclear(_, detail): throw NativeControlError("\(detail) Originalbeleg \(reference) prüfen.")
        case let .failed(detail): throw NativeControlError("\(detail) Beleg: \(reference).")
        }
    }
}
