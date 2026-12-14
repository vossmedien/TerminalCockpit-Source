import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature

@MainActor
enum CockpitGlobalStopGoalMemory {
    static let key = "cockpit.global-stop.active-goal-bindings"

    static func record(running: [WorkspaceSession], defaults: UserDefaults = .cockpit) {
        let byID = Dictionary(running.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var bindings: [String: GoalResumeAuthorization] = [:]
        for observation in CockpitNativeGoalObservation.latestGoals {
            let reference = observation.reference
            guard let session = byID[reference.sessionID],
                  session.accountID == reference.accountID,
                  session.effectiveHistoryAccountID == reference.historyAccountID,
                  session.threadID == reference.threadID,
                  let authorization = GoalResumeAuthorization(observation: observation) else { continue }
            bindings[session.id.rawValue.uuidString] = authorization
        }
        // Keep an explicit empty record on encoding failure: absence would enable legacy fallback.
        defaults.set((try? JSONEncoder().encode(bindings)) ?? Data("{}".utf8), forKey: key)
    }

    /// A prior build kept the same exact binding under the restart key. Only use it when this
    /// global-stop record predates the dedicated key; an empty new record must stay empty.
    static func take(
        session: WorkspaceSession, goal: CodexThreadGoalSnapshot,
        defaults: UserDefaults = .cockpit,
    ) -> GoalResumeAuthorization? {
        let source = defaults.data(forKey: key) == nil ? CockpitRunningSessionMemory.goalBindingsKey : key
        guard let data = defaults.data(forKey: source),
              var bindings = try? JSONDecoder().decode([String: GoalResumeAuthorization].self, from: data),
              let authorization = bindings.removeValue(forKey: session.id.rawValue.uuidString),
              authorization.matches(session, goal: goal),
              let remaining = try? JSONEncoder().encode(bindings) else { return nil }
        defaults.set(remaining, forKey: source)
        return defaults.synchronize() && defaults.data(forKey: source) == remaining ? authorization : nil
    }
}

@MainActor
private enum GlobalStopRestartBatch {
    static var isRunning = false
}

extension CockpitRootView {
    static let sessionsRunningBeforeStopKey = "cockpit.global-stop.last-running"

    /// Only the tiles that ran right before the last global stop are eligible for its restart.
    var sessionsRunningBeforeStop: [WorkspaceSession] {
        let ids = Set(UserDefaults.cockpit.stringArray(forKey: Self.sessionsRunningBeforeStopKey) ?? [])
        guard !ids.isEmpty else { return [] }
        return workspaceSessions.filter {
            ids.contains($0.id.rawValue.uuidString) && runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning != true
        }
    }

    /// The global unlock restarts its remembered cohort. Independent session/project stops remain
    /// in force, and failed restores stay remembered for a later retry.
    func restartSessionsRunningBeforeStop() {
        guard isPrimaryWindow, !GlobalStopRestartBatch.isRunning,
              let permit = CockpitGlobalStopPolicy.shared.workPermit() else { return }
        let sessions = sessionsRunningBeforeStop
        guard !sessions.isEmpty else { return }
        GlobalStopRestartBatch.isRunning = true
        Task {
            await restartRememberedSessions(sessions, permit: permit)
        }
    }

    private func restartRememberedSessions(
        _ sessions: [WorkspaceSession], permit: CockpitGlobalStopPermit,
    ) async {
        defer { GlobalStopRestartBatch.isRunning = false }
        let activeGoals = Set((UserDefaults.cockpit.stringArray(forKey: "cockpit.global-stop.last-active-goals") ?? [])
            .compactMap(UUID.init(uuidString:)))
        var restarted = Set<SessionID>()
        for session in sessions {
            guard CockpitGlobalStopPolicy.shared.isCurrent(permit) else { return }
            if await restoreRememberedSession(session, permit: permit, activeGoals: activeGoals) {
                restarted.insert(session.id)
            }
        }
        guard CockpitGlobalStopPolicy.shared.isCurrent(permit) else { return }
        let remaining = Set(UserDefaults.cockpit.stringArray(forKey: Self.sessionsRunningBeforeStopKey) ?? [])
            .subtracting(restarted.map(\.rawValue.uuidString))
        UserDefaults.cockpit.set(remaining.sorted(), forKey: Self.sessionsRunningBeforeStopKey)
        let message = String(
            localized: "\(restarted.count) von \(sessions.count) zuvor laufenden Sessions laufen wieder.",
            bundle: .main,
        )
            + " " + String(localized: "Übrige bleiben für einen erneuten Versuch gespeichert.", bundle: .main)
        projectNotice = ProjectNotice(title: String(localized: "Wiederanlauf geprüft", bundle: .main), message: message)
        await resumeCoordinatorRunningBeforeGlobalStop()
    }

    private func restoreRememberedSession(
        _ session: WorkspaceSession, permit: CockpitGlobalStopPermit, activeGoals: Set<UUID>,
    ) async -> Bool {
        let binding = SessionGoalBinding(session)
        guard let current = workspaceSessions.first(where: { binding.matches($0) }),
              sameRememberedSession(session, current),
              workspaceTiles.isVisible(current.id), !scopeStopped(current), current.threadID != nil
        else { return false }
        await restore(
            current.awaitingRestoration(), focusAfterRestore: false,
            reviewedPermissions: requiresImportedSessionReview(current) ? current.permissions : nil,
            resumes: true, recordsManualOpen: false,
            stillWanted: { candidate in
                CockpitGlobalStopPolicy.shared.isCurrent(permit) && sameRememberedSession(session, candidate)
                    && workspaceSessions.contains(where: { sameRememberedSession(session, $0) })
                    && workspaceTiles.isVisible(candidate.id) && !scopeStopped(candidate)
            },
        )
        guard let runtime = runtimeStore.runtime(for: current.id), runtime.lifecycle.isRunning,
              let process = runtime.lifecycle.existingProcessIdentity else { return false }
        if activeGoals.contains(current.id.rawValue), !current.isClaudeSession,
           let threadID = current.threadID, let connector = orchestrationConnector,
           let lease = try? await connector.existingRetainedGoalLease(
               accountID: current.accountID, sessionID: current.id,
               historyAccountID: current.effectiveHistoryAccountID, threadID: threadID,
           ), runtimeStore.runtime(for: current.id) === runtime,
           runtime.lifecycle.isRunning, runtime.lifecycle.existingProcessIdentity == process,
           let goal = try? await lease.readGoal(),
           runtimeStore.runtime(for: current.id) === runtime,
           runtime.lifecycle.isRunning, runtime.lifecycle.existingProcessIdentity == process,
           [.paused, .usageLimited].contains(goal.state) {
            return await resumeRememberedNativeGoal(
                current, goal: goal, lease: lease, wasRememberedRunning: true,
                permit: permit, fromGlobalStop: true,
            )
        }
        return true
    }

    private func sameRememberedSession(_ expected: WorkspaceSession, _ current: WorkspaceSession) -> Bool {
        Self.sameCompanionInstructionBinding(expected, current)
            && expected.model == current.model && expected.reasoning == current.reasoning
    }
}
