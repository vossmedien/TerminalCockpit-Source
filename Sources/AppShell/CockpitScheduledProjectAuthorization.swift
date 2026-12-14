import AutomationDomain
import Foundation

extension CockpitRootView {
    /// Existing filesystem/SQL hooks remain synchronous at mutation; only the lease check suspends.
    func scheduledProjectStorageAuthorization(
        _ run: ScheduledRun?, permit: CockpitGlobalStopPermit,
    ) -> @Sendable () throws -> Void {
        let stop = CockpitGlobalStopPolicy.shared.storageAuthorization(permit)
        guard let run else { return stop }
        let check: @MainActor @Sendable () throws -> Void = {
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            guard !Task.isCancelled, isPrimaryWindow, didBootstrapWorkspace,
                  !CockpitRunningSessionMemory.isTerminating,
                  !CockpitRunningSessionMemory.isOrchestrationPausedByUser,
                  !CockpitStopScope.pauses(run.actionSnapshot.target, latch: .shared),
                  orchestration?.state.settings.mode == .steer, orchestration?.isPaused == false,
                  case .ready = scheduledOrchestratorReadiness(run.actionSnapshot, run, checkingBusy: false) else {
                throw SessionInputNotWanted()
            }
        }
        return {
            try stop()
            if Thread.isMainThread {
                try MainActor.assumeIsolated { try check() }
            } else {
                try DispatchQueue.main.sync { try MainActor.assumeIsolated { try check() } }
            }
        }
    }
}
