import Foundation
import Observation

@MainActor
@Observable
final class CockpitGlobalStopController {
    private(set) var isStopping = false
    private(set) var lastReport: CockpitGlobalStopReport?
    /// The global latch, or one session's or project's: the same discovery and stop for both.
    @ObservationIgnored let latch: any CockpitStopLatching
    @ObservationIgnored private let origin: CockpitStopOrigin?
    @ObservationIgnored private let cancelPendingWork: @MainActor () -> Void
    @ObservationIgnored private let actionSources: [CockpitGlobalStopActionSource]
    @ObservationIgnored private var stopTask: Task<CockpitGlobalStopReport, Never>?

    convenience init(
        policy: CockpitGlobalStopPolicy,
        origin: CockpitStopOrigin? = nil,
        cancelPendingWork: @escaping @MainActor () -> Void,
        actionSources: [CockpitGlobalStopActionSource],
    ) {
        self.init(latch: policy, origin: origin, cancelPendingWork: cancelPendingWork, actionSources: actionSources)
    }

    init(
        latch: any CockpitStopLatching,
        origin: CockpitStopOrigin? = nil,
        cancelPendingWork: @escaping @MainActor () -> Void,
        actionSources: [CockpitGlobalStopActionSource],
    ) {
        self.latch = latch
        self.origin = origin
        self.cancelPendingWork = cancelPendingWork
        self.actionSources = actionSources
    }

    /// Call directly from the user action, before starting a Task: no deferred latch window.
    func requestStop() {
        _ = beginStop()
    }

    /// Concurrent callers join the same attempt. Caller cancellation cannot cancel the stop task.
    func stop() async -> CockpitGlobalStopReport {
        await beginStop().value
    }

    private func beginStop() -> Task<CockpitGlobalStopReport, Never> {
        if let stopTask {
            return stopTask
        }
        let startedAt = Date()
        let activation = origin.map { latch.beginStop(origin: $0) } ?? latch.beginStop()
        isStopping = true
        let task = Task { @MainActor in
            await self.performStop(activation: activation, startedAt: startedAt)
        }
        stopTask = task
        // Claim single-flight before callbacks can re-enter. This MainActor task cannot run
        // until the synchronous cancellation hook has returned.
        cancelPendingWork()
        return task
    }

    private func performStop(
        activation: CockpitGlobalStopPolicy.Activation, startedAt: Date,
    ) async -> CockpitGlobalStopReport {
        var failures: [CockpitGlobalStopFailure] = []
        if let errorType = activation.persistenceErrorType {
            failures.append(.init(stage: .persistence, sourceID: "latch", actionID: nil, errorType: errorType))
        }
        // Discover all identities before stopping parents; retained children must not disappear
        // from ownership inventory merely because a frontend or backend has already exited.
        let actions = await discoverActions(failures: &failures)
        var successful: [CockpitGlobalStopAction.Identity] = []
        for action in actions {
            do {
                try await action.stop()
                successful.append(action.id)
            } catch {
                failures.append(.init(
                    stage: .action, sourceID: action.id.binding, actionID: action.id,
                    errorType: String(reflecting: type(of: error)),
                ))
            }
        }
        let report = CockpitGlobalStopReport(
            startedAt: startedAt, finishedAt: Date(), successfulActions: successful, failures: failures,
        )
        latch.finishStop(activation.id)
        lastReport = report
        isStopping = false
        stopTask = nil
        return report
    }

    private func discoverActions(failures: inout [CockpitGlobalStopFailure]) async -> [CockpitGlobalStopAction] {
        var actions: [CockpitGlobalStopAction] = []
        var seen: Set<CockpitGlobalStopAction.Identity> = []
        for source in actionSources {
            do {
                for action in try await source.discover() where seen.insert(action.id).inserted {
                    actions.append(action)
                }
            } catch {
                failures.append(.init(
                    stage: .discovery, sourceID: source.id, actionID: nil,
                    errorType: String(reflecting: type(of: error)),
                ))
            }
        }
        return actions
    }
}
