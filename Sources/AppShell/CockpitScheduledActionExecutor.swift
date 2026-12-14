import AutomationDomain
import CockpitInboxFeature
import SchedulingFeature

/// Composes scheduling with the existing native dispatch path. It owns no input queue or receipt ledger.
@MainActor
public final class CockpitScheduledActionExecutor: ScheduledActionExecuting {
    public typealias Check = @MainActor @Sendable (ScheduledAction, ScheduledRun) async -> ScheduledReadiness
    public typealias Delivery = @MainActor @Sendable (ScheduledAction, ScheduledRun) async -> ScheduledDelivery

    private var check: Check?
    private var delivery: Delivery?
    private var reconciliation: Delivery?

    public init() {}

    public func configure(readiness: @escaping Check, deliver: @escaping Delivery, reconcile: @escaping Delivery) {
        check = readiness
        delivery = deliver
        reconciliation = reconcile
    }

    public func readiness(for action: ScheduledAction, run: ScheduledRun) async -> ScheduledReadiness {
        guard let permit = CockpitGlobalStopPolicy.shared.workPermit() else {
            return .wait("Alle Aktionen sind gestoppt.")
        }
        guard action == run.actionSnapshot, let check else {
            return .wait("Die native Ausführung ist noch nicht verbunden.")
        }
        guard !CockpitStopScope.pauses(action.target, latch: .shared) else {
            return .wait("Bereich gestoppt; der Lauf wartet auf „Fortsetzen“.")
        }
        let result = await check(action, run)
        guard CockpitGlobalStopPolicy.shared.isCurrent(permit) else {
            return .wait("Die Ausführung wurde gestoppt.")
        }
        return result
    }

    public func deliver(_ action: ScheduledAction, run: ScheduledRun) async -> ScheduledDelivery {
        guard let permit = CockpitGlobalStopPolicy.shared.workPermit() else {
            return .failed("Zustellung nicht begonnen: Alle Aktionen sind gestoppt.")
        }
        guard run.status == .sending, action == run.actionSnapshot, let delivery else {
            return .failed("Zustellung nicht begonnen: Ausführung ist nicht verbunden.")
        }
        // The durable sending transition awaited SQLite. Session/dialog/account state may have changed meanwhile.
        switch await readiness(for: action, run: run) {
        case .ready:
            guard CockpitGlobalStopPolicy.shared.isCurrent(permit) else {
                return .failed("Zustellung nicht begonnen: Die Ausführung wurde gestoppt.")
            }
            return await delivery(action, run)
        case let .wait(reason), let .reject(reason):
            return .failed("Zustellung nicht begonnen: " + reason)
        }
    }

    public func reconcile(_ action: ScheduledAction, run: ScheduledRun) async -> ScheduledDelivery {
        guard let reconciliation else {
            return .unknown("Die native Ausführung ist nicht verbunden; der frühere Versand bleibt ungeklärt.")
        }
        return await reconciliation(action, run)
    }
}
