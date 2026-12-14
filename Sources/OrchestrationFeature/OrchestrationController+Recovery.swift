import CoreDomain
import Foundation

public extension OrchestrationController {
    func reconcileDelivery(_ actionID: UUID) async {
        guard let decision = state.journal.first(where: { $0.actionID == actionID }),
              decision.deliveryState == .unknown,
              let task = state.tasks.first(where: { $0.id == decision.taskID }),
              let context = contexts.values.first(where: {
                  state.settings.selectedSessions.contains($0.identity)
                      && $0.identity.accountID == decision.target.accountID
                      && $0.identity.projectID == decision.target.projectID
                      && $0.identity.threadID == decision.target.threadID
              })
        else {
            notice = OrchestrationError.notManaged.localizedDescription
            return
        }
        let expectedGeneration = generation
        do {
            if decision.actionKind == .quotaPause {
                try await reconcileQuotaPause(decision, context: context)
                return
            }
            let receipt = try await runtime.reconcile(decision, for: context)
            guard generation == expectedGeneration,
                  state.journal.first(where: { $0.actionID == actionID })?.deliveryState == .unknown
            else { return }
            if let receipt {
                recordReceipt(receipt, decision: decision)
            } else {
                changeDecision(actionID) {
                    $0.outcome = String(
                        localized: "Keine eindeutige Annahme gefunden. Es wurde nichts erneut gesendet.",
                        bundle: .main,
                    )
                }
            }
            try await persist()
            if receipt != nil {
                snapshots[task.id] = nil
                enqueue(task.id)
                scheduleEvaluation()
            }
        } catch { notice = error.localizedDescription }
    }

    func closeUnknownDelivery(_ actionID: UUID) async {
        guard state.journal.contains(where: { $0.actionID == actionID && $0.deliveryState == .unknown }) else { return }
        await pause()
        changeDecision(actionID) {
            $0.deliveryState = .failed
            $0.outcome = String(
                localized: "Unklare Zustellung vom Nutzer abgeschlossen; keine erneute Zustellung.",
                bundle: .main,
            )
        }
        notice = String(localized: "Orchestrierung pausiert. Prüfe den Arbeitsstand vor dem Fortsetzen.", bundle: .main)
        do { try await persist() } catch { fail(error) }
    }
}

extension OrchestrationController {
    func recoverInterruptedDeliveries() -> Bool {
        var changed = false
        for index in state.journal.indices {
            switch state.journal[index].deliveryState {
            case .preparingDelivery:
                state.journal[index].deliveryState = .cancelled
                state.journal[index].outcome = String(
                    localized: "Vor der Zustellung unterbrochen. Es wurde kein Auftrag gesendet.", bundle: .main,
                )
            case .sending:
                state.journal[index].deliveryState = .unknown
            default: continue
            }
            state.journal[index].updatedAt = Date()
            changed = true
        }
        return changed
    }
}
