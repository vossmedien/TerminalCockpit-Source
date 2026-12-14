import CodexAPI
import CoreDomain
import Foundation
import SwiftUI

enum RestartRecoveryPlan {
    static let parallelism = 4
}

/// Remembers running CLI sessions across app restarts without treating shutdown as a user stop.
@MainActor
public enum CockpitRunningSessionMemory {
    public static var isTerminating = false {
        willSet {
            if newValue, !isTerminating {
                CockpitTurnContinuation.beforeTermination?()
            }
        }
    }

    static let key = "cockpit.restore.running-session-ids"
    static let enabledKey = "cockpit.sessions.resume-running-after-restart"
    static let activeGoalsKey = "cockpit.restore.active-goal-session-ids"
    static let orchestrationRunningKey = "cockpit.restore.orchestration-running"

    static let goalBindingsKey = "cockpit.restore.active-goal-bindings"

    static let userPausedKey = "cockpit.orchestration.paused-by-user"

    /// Only an explicit pause by the user keeps the coordinator paused across restarts;
    /// automatic pauses (lost connection, quota) are retried and resumed.
    public static var isOrchestrationPausedByUser: Bool {
        get { UserDefaults.cockpit.bool(forKey: userPausedKey) }
        set { UserDefaults.cockpit.set(newValue, forKey: userPausedKey) }
    }

    /// Whether the coordinator was running (not paused) when the app terminated.
    public static func recordOrchestrationRunning(_ running: Bool, defaults: UserDefaults = .cockpit) {
        defaults.set(running, forKey: orchestrationRunningKey)
    }

    public static func recordOrchestrationAtTermination(
        _ running: Bool, globalStopActive: Bool, defaults: UserDefaults = .cockpit,
    ) {
        guard !globalStopActive else { return }
        recordOrchestrationRunning(running, defaults: defaults)
    }

    public static func recordOrchestrationAtTermination(_ running: Bool) {
        recordOrchestrationAtTermination(running, globalStopActive: CockpitGlobalStopPolicy.shared.isStopped)
    }

    /// A later explicit pause supersedes a coordinator restart remembered at global stop.
    public static func recordExplicitOrchestrationPause(defaults: UserDefaults = .cockpit) {
        defaults.set(false, forKey: orchestrationRunningKey)
        defaults.set(true, forKey: userPausedKey)
    }

    /// Stores exact goal bindings authorized for restart, including blocked goals on running sessions.
    public static func recordActiveGoals(_ sessionIDs: Set<SessionID>, defaults: UserDefaults = .cockpit) {
        let originallyRunning = Set(load(defaults).map(SessionID.init(rawValue:)))
        let blocked = RestartNativeGoalResume.rememberedBlockedGoalIDs(
            observations: CockpitNativeGoalObservation.latestGoals,
            originallyRunning: originallyRunning,
        )
        let candidates = sessionIDs.union(blocked)
        defaults.set(candidates.map(\.rawValue.uuidString).sorted(), forKey: activeGoalsKey)
        guard isTerminating else { return }
        var bindings: [String: GoalResumeAuthorization] = [:]
        for observation in CockpitNativeGoalObservation.latestGoals
            where candidates.contains(observation.reference.sessionID) {
            let allowBlocked = blocked.contains(observation.reference.sessionID)
            bindings[observation.reference.sessionID.rawValue.uuidString] = .init(
                observation: observation, allowBlocked: allowBlocked,
            )
        }
        defaults.set(try? JSONEncoder().encode(bindings), forKey: goalBindingsKey)
    }

    /// Goals remembered from an earlier restart that were not yet confirmed active again.
    public static var pendingActiveGoals: Set<SessionID> {
        Set(activeGoals().map(SessionID.init(rawValue:)))
    }

    static let observedActiveGoalsKey = "cockpit.restore.observed-active-goal-session-ids"

    /// Continuously recorded while the app runs, so even a crash or a failed read at quit keeps
    /// the knowledge which goals were working.
    static func recordObservedActiveGoals(_ sessionIDs: Set<SessionID>, defaults: UserDefaults = .cockpit) {
        defaults.set(sessionIDs.map(\.rawValue.uuidString).sorted(), forKey: observedActiveGoalsKey)
    }

    static func observedActiveGoals(_ defaults: UserDefaults = .cockpit) -> Set<SessionID> {
        Set((defaults.stringArray(forKey: observedActiveGoalsKey) ?? [])
            .compactMap(UUID.init(uuidString:)).map(SessionID.init(rawValue:)))
    }

    static func goalsToResume(_ defaults: UserDefaults = .cockpit) -> Set<UUID> {
        let observed = (defaults.stringArray(forKey: observedActiveGoalsKey) ?? []).compactMap(UUID.init(uuidString:))
        return activeGoals(defaults).union(observed)
    }

    static func activeGoals(_ defaults: UserDefaults = .cockpit) -> Set<UUID> {
        Set((defaults.stringArray(forKey: activeGoalsKey) ?? []).compactMap(UUID.init(uuidString:)))
    }

    static func forgetActiveGoal(_ id: UUID, defaults: UserDefaults = .cockpit) {
        defaults.set(activeGoals(defaults).subtracting([id]).map(\.uuidString).sorted(), forKey: activeGoalsKey)
        _ = takeGoalAuthorization(id, defaults: defaults)
    }

    /// Consume before waiting: a crashed or abandoned recovery never authorizes a later user pause.
    static func takeGoalAuthorization(_ id: UUID, defaults: UserDefaults = .cockpit) -> GoalResumeAuthorization? {
        let remembered = activeGoals(defaults).contains(id) || observedActiveGoals(defaults)
            .contains(SessionID(rawValue: id))
            || load(defaults).contains(id)
        let observed = observedGoalAuthorizations(defaults)
        let shutdown = goalAuthorizations(defaults)
        guard observed != nil || shutdown != nil else { return nil }
        var remainingObserved = observed ?? [:]
        var remainingShutdown = shutdown ?? [:]
        let authorization = remainingObserved.removeValue(forKey: id.uuidString)
            ?? remainingShutdown[id.uuidString]
        remainingShutdown[id.uuidString] = nil
        guard let observedData = try? JSONEncoder().encode(remainingObserved),
              let shutdownData = try? JSONEncoder().encode(remainingShutdown) else { return nil }
        defaults.set(observedData, forKey: observedGoalBindingsKey)
        defaults.set(shutdownData, forKey: goalBindingsKey)
        return defaults.synchronize() && defaults.data(forKey: observedGoalBindingsKey) == observedData
            && defaults.data(forKey: goalBindingsKey) == shutdownData && remembered ? authorization : nil
    }

    static func forgetObservedActiveGoal(_ id: UUID, defaults: UserDefaults = .cockpit) {
        recordObservedActiveGoals(Set(observedActiveGoals(defaults).filter { $0.rawValue != id }), defaults: defaults)
    }

    /// A successfully closed tile is no longer a restart candidate, even if an earlier launch
    /// remembered its running process or active goal. Native thread and Goal records stay intact.
    static func forgetRestartRecovery(_ id: SessionID, defaults: UserDefaults = .cockpit) {
        let raw = id.rawValue
        defaults.set(load(defaults).subtracting([raw]).map(\.uuidString).sorted(), forKey: key)
        forgetActiveGoal(raw, defaults: defaults)
        forgetObservedActiveGoal(raw, defaults: defaults)
    }

    /// A restart entry needs a tile: the app resumes what the workspace still shows. Archiving or
    /// cleaning up a session removed its tile but left its entry, and every start carried it again.
    @discardableResult
    static func retain(sessions: Set<SessionID>, defaults: UserDefaults = .cockpit) -> Int {
        let kept = Set(sessions.map(\.rawValue))
        let dropped = load(defaults).subtracting(kept)
        guard !dropped.isEmpty else { return 0 }
        for id in dropped {
            forgetRestartRecovery(SessionID(rawValue: id), defaults: defaults)
        }
        return dropped.count
    }

    static func load(_ defaults: UserDefaults = .cockpit) -> Set<UUID> {
        Set((defaults.stringArray(forKey: key) ?? []).compactMap(UUID.init(uuidString:)))
    }

    static func record(previous: Set<UUID>, current: Set<UUID>, defaults: UserDefaults = .cockpit) {
        var memory = load(defaults)
        memory.formUnion(current.subtracting(previous))
        if !isTerminating {
            memory.subtract(previous.subtracting(current))
        }
        defaults.set(memory.map(\.uuidString).sorted(), forKey: key)
    }

    static func isEnabled(_ defaults: UserDefaults = .cockpit) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }
}

extension CockpitRootView {
    var runningSessionIDs: Set<UUID> {
        Set(workspaceSessions.lazy
            .filter { runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true }
            .map(\.id.rawValue))
    }

    func recordRunningSessions(previous: Set<UUID>, current: Set<UUID>) {
        guard didBootstrapWorkspace, isPrimaryWindow else { return }
        CockpitRunningSessionMemory.record(previous: previous, current: current)
        CockpitNativeGoalObservation.updateVisibleRunning(
            workspaceSessions, tiles: workspaceTiles, runtimeStore: runtimeStore,
        )
    }
}
