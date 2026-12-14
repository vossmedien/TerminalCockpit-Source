import CoreDomain
import Foundation
import SchedulingFeature

extension CockpitRootView {
    /// The scheduler consumes existing business acceptance without promoting the native receipt.
    func scheduledWorkPackageAcceptance(_ record: NativeInstructionRecord) async -> ScheduledDelivery {
        let receipt = record.receipt
        guard let controller = orchestration,
              let session = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }) else {
            return .waiting("Die verwaltete Arbeitspaketbindung fehlt noch.")
        }
        let binding = scheduledWorkerGoalBinding(session)
        do {
            guard try await instructionWorkerGoalIsObserved(record) else {
                return .waiting("Der eigene Goalstart dieses geplanten Workers ist noch nicht nativ belegt.")
            }
            let state = controller.state
            let accepted = try await controller.persistedInstructionWorkAcceptance(record)
            guard let current = try await NativeInstructionJournal.shared.lookup(receipt.intentID),
                  current == record, orchestration === controller, binding(),
                  controller.instructionWorkAcceptanceIsCurrent(record, observed: state),
                  let thread = receipt.observedThreadID,
                  workspaceSessions.contains(where: {
                      $0.id == receipt.target.sessionID && $0.accountID == receipt.target.accountID
                          && $0.projectID == receipt.target.projectID && $0.threadID == thread
                  }) else { return .waiting("Die Ergebniszuordnung hat sich während der Prüfung geändert.") }
            return accepted
                ? .verified(
                    receiptID: receipt.receiptID.uuidString,
                    detail: "Alle gebundenen Arbeitspakete fachlich verifiziert.",
                )
                : .resultSubmitted(
                    receiptID: receipt.receiptID.uuidString,
                    detail: "Native Antwort vorgelegt; fachliche Abnahme offen.",
                )
        } catch {
            return .waiting("Der genaue native Ergebnisbeleg konnte noch nicht gelesen werden.")
        }
    }
}
