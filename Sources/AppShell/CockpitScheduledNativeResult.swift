import CodexAPI
import CoreDomain
import Foundation
import SchedulingFeature

extension CockpitRootView {
    /// Read the exact accepted turn. This observes output and never submits or retries an instruction.
    func scheduledNativeResult(_ receipt: NativeInstructionReceipt) async -> ScheduledDelivery {
        let journal = NativeInstructionJournal.shared
        guard let record = try? await journal.lookup(receipt.intentID), record.receipt == receipt else {
            return .waiting("Die dauerhafte Ergebniszuordnung wird noch verbunden.")
        }
        if [.resultSubmitted, .verified].contains(receipt.phase), let draft = record.workDraft,
           let saved = orchestration?.state.workPackages.first(where: { $0.id == draft.workPackageID })?.resultPackage,
           saved.source.receiptID == receipt.receiptID, saved.source.intentID == receipt.intentID,
           saved.source.turnID == receipt.nativeTurnID,
           saved.source.threadID == receipt.observedThreadID {
            return await scheduledWorkPackageAcceptance(record)
        }
        if receipt.phase == .verified, record.workDraft != nil {
            return .waiting("Die native Antwort konnte noch nicht beim gebundenen Arbeitspaket gespeichert werden.")
        }
        guard receipt.phase == .accepted || (receipt.phase == .resultSubmitted && record.workDraft != nil) else {
            return CockpitAutomationReceipt.scheduled(receipt)
        }
        let engine = receipt.target.engineIdentifier
        guard engine == "claude" || (engine == "codex" && sessionCommands != nil),
              let threadID = receipt.observedThreadID ?? receipt.target.threadID,
              let turnID = receipt.nativeTurnID,
              scheduledResultSessionMatches(receipt, threadID: threadID) else {
            return .waiting("Die native Ergebnisquelle ist noch nicht eindeutig erreichbar.")
        }
        do {
            guard let result = try await scheduledNativeTurnResult(receipt, threadID: threadID, turnID: turnID)
            else { return .waiting("Die Laufzeit bietet noch keinen nativen Ergebnisbeleg.") }
            guard let current = try await journal.lookup(receipt.intentID),
                  current.receipt == receipt,
                  scheduledResultSessionMatches(receipt, threadID: threadID),
                  result.threadID == threadID, result.turnID == turnID else {
                return .waiting("Die Ergebniszuordnung hat sich während der Prüfung geändert.")
            }
            guard result.lookup == .found else {
                return .waiting("Der angenommene Turn fehlt im begrenzt gelesenen Ergebnisverlauf.")
            }
            return try await recordScheduledNativeResult(result, record: current)
        } catch {
            return .waiting("Der genaue native Ergebnisbeleg konnte noch nicht gelesen werden.")
        }
    }

    private func scheduledResultSessionMatches(_ receipt: NativeInstructionReceipt, threadID: String) -> Bool {
        workspaceSessions.contains {
            $0.id == receipt.target.sessionID && $0.accountID == receipt.target.accountID
                && $0.projectID == receipt.target.projectID && $0.threadID == threadID
                && $0.isClaudeSession == (receipt.target.engineIdentifier == "claude")
        } && (receipt.target.threadID == nil || receipt.target.threadID == threadID)
    }

    /// The reader follows the receipt's engine; a Claude turn is read from its own transcript.
    private func scheduledNativeTurnResult(
        _ receipt: NativeInstructionReceipt, threadID: String, turnID: String,
    ) async throws -> CodexNativeTurnResult? {
        guard receipt.target.engineIdentifier == "claude" else {
            guard let commands = sessionCommands else { return nil }
            return try await commands.nativeTurnResult(
                accountID: receipt.target.accountID, threadID: threadID, turnID: turnID,
            )
        }
        guard let session = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }) else { return nil }
        return await CockpitClaudeNativeTurnResult.read(
            threadID: threadID, turnID: turnID, workingDirectory: URL(fileURLWithPath: session.path),
            configurationDirectory: ClaudeAccountsController.shared.configurationDirectory(for: session.accountID),
        )
    }

    private func recordScheduledNativeResult(
        _ result: CodexNativeTurnResult, record: NativeInstructionRecord,
    ) async throws -> ScheduledDelivery {
        let receipt = record.receipt
        switch result.status {
        case .inProgress:
            return .working(receiptID: receipt.receiptID.uuidString)
        case .failed:
            return .failed("Der angenommene native Turn ist fehlgeschlagen; keine automatische Wiederholung.")
        case .interrupted:
            return .failed("Der angenommene native Turn wurde unterbrochen; keine automatische Wiederholung.")
        case .unknown:
            return .waiting("Der native Ergebnisstatus ist noch unbekannt.")
        case .completed:
            return try await recordCompletedScheduledNativeResult(result, record: record)
        }
    }

    private func recordCompletedScheduledNativeResult(
        _ result: CodexNativeTurnResult, record: NativeInstructionRecord,
    ) async throws -> ScheduledDelivery {
        let receipt = record.receipt
        guard let answer = result.answer, !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              result.answerCoverage != .none else {
            return .waiting("Der native Turn ist beendet; ein Antwortbeleg fehlt noch.")
        }
        guard try await instructionWorkerGoalIsObserved(record) else {
            return .waiting("Der eigene Goalstart dieses geplanten Workers ist noch nicht nativ belegt.")
        }
        if record.workDraft != nil {
            guard let controller = orchestration,
                  await controller.recordAcceptedInstructionResult(record, result: result) != nil else {
                return .waiting(
                    "Die native Antwort konnte noch nicht beim gebundenen Arbeitspaket gespeichert werden.",
                )
            }
        }
        guard let current = try await NativeInstructionJournal.shared.lookup(receipt.intentID),
              current.receipt == receipt, scheduledResultSessionMatches(receipt, threadID: result.threadID) else {
            return .waiting("Die Ergebniszuordnung hat sich während der Prüfung geändert.")
        }
        if receipt.phase == .resultSubmitted {
            return await scheduledWorkPackageAcceptance(record)
        }
        let detail = scheduledResultDetail(result)
        let submitted = try await NativeInstructionJournal.shared.transition(
            receipt.intentID, to: .resultSubmitted, detail: detail,
        )
        return CockpitAutomationReceipt.scheduled(submitted)
    }

    private func scheduledResultDetail(_ result: CodexNativeTurnResult) -> String {
        var detail = "Native Antwort vorgelegt; fachliche Abnahme offen."
        if result.answerCoverage == .legacyUnphased {
            detail += " Die Laufzeit kennzeichnet die Antwort nicht ausdrücklich als final."
        }
        if result.answerClipped {
            detail += " Der gelesene Antwortauszug ist gekürzt."
        }
        return detail
    }
}
