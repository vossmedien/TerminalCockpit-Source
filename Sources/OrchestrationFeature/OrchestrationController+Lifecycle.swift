import CoreDomain
import Foundation

public extension OrchestrationController {
    /// Loads the stored state once at start.
    internal func loadPersistentState() async {
        do {
            state = try await persistence.loadOrchestration()
            await loadParkedSessions()
            didLoad = true
            for index in state.tasks.indices {
                state.tasks[index].snapshot.isFresh = false
            }
            invalidateWorkPackageExecutions()
            let recovered = recoverInterruptedDeliveries()
            let adopted = adoptAutomaticModelChoice()
            let registered = state.settings.adoptRegisterModelChoice()
            let expired = removeExpiredChat()
            if removeEmptyObservations() || recovered || adopted || registered || expired {
                try await persist()
            }
            isPaused = true
            if state.settings.enabled {
                notice = String(
                    localized: "Auswahl und Verbindungen prüfen, dann Orchestrierung fortsetzen.",
                    bundle: .main,
                )
            }
            startQuotaMonitoring()
        } catch { fail(error) }
    }

    func deselect(_ identity: OrchestrationSessionIdentity) async {
        generation += 1
        state.settings.selectedSessions.removeAll { $0 == identity }
        invalidateWorkPackageExecutions(owner: identity)
        for task in state.tasks where task.responsibleSession == identity {
            enqueueDependents(of: task.id)
        }
        invalidatePendingDecisions()
        do {
            try await persist()
            scheduleEvaluation()
        } catch { fail(error) }
    }

    internal func validateAccountReserves(_ settings: OrchestrationSettings) -> Bool {
        let reserves = settings.accountReserves ?? []
        guard reserves.allSatisfy({ (0 ... 100).contains($0.remainingPercent) }),
              Set(reserves.map(\.accountID)).count == reserves.count else {
            notice = String(
                localized: "Kontingentreserven müssen eindeutig und zwischen 0 und 100 % liegen.",
                bundle: .main,
            )
            return false
        }
        return true
    }

    func bootstrap() async {
        guard !didLoad else { return }
        if let bootstrapTask {
            await bootstrapTask.value
            return
        }
        let task = Task { await loadPersistentState() }
        bootstrapTask = task
        await task.value
        bootstrapTask = nil
    }
}
