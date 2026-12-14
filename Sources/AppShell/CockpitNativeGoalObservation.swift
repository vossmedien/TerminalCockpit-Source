import CodexAPI
import CoreDomain
import Foundation
import OpenCodeAdapter
import OrchestrationFeature
import SessionFeature

/// Observes visible Codex goals and OpenCode plugin goals, including sessions outside orchestration.
/// Only Codex read failures preserve that session's last observed active state for recovery.
@MainActor
public enum CockpitNativeGoalObservation {
    struct Reference: Hashable, Sendable {
        let sessionID: SessionID
        let accountID: AccountID
        let historyAccountID: AccountID
        let threadID: String
        let workingDirectory: String
    }

    /// Kept as a callsite-compatible name; stopped visible original threads are included too.
    static var visibleRunning: [Reference] = []
    static var visibleOpenCode: [Reference] = []
    /// Plugin goals stay out of Codex adoption, pause reconciliation and resume authorisations.
    static var openCodeGoals: [Reference: OpenCodeGoalState] = [:]
    static var openCodeReadAt = Date.distantPast
    struct Observation: Equatable {
        let reference: Reference
        let goal: CodexThreadGoalSnapshot?
        let readStartedAt: Date
        let observedAt: Date = .init()

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.reference == rhs.reference && lhs.goal == rhs.goal && lhs.readStartedAt == rhs.readStartedAt
        }
    }

    /// An input of the session facts (`CockpitSessionFactsInputs`). Every write counts: `==` of an
    /// observation ignores `observedAt`, which the 90 s window reads.
    static var latestGoals: [Observation] = [] {
        didSet { CockpitSessionFactsInputs.changed() }
    }

    /// False until the first Goal read after launch has finished.
    static var hasRead = false

    /// A confirmed missing goal is still a result. Compare the native reads, not the time spent
    /// assembling the rest of the coordinator snapshot after its Goal read.
    static func freshestStatus(
        coordinator: (status: String?, readStartedAt: Date?)?,
        independent: (status: String?, readStartedAt: Date)?,
    ) -> String? {
        if let coordinator,
           (coordinator.readStartedAt ?? .distantFuture) >= (independent?.readStartedAt ?? .distantPast) {
            return coordinator.status
        }
        return independent?.status
    }

    static func activeGoalIDs(
        verifiedActive: Set<SessionID>, unreadable: Set<SessionID>,
        previouslyActive: Set<SessionID>, otherActive: Set<SessionID>,
    ) -> Set<SessionID> {
        verifiedActive.union(previouslyActive.intersection(unreadable)).union(otherActive)
    }

    static func updateVisibleRunning(
        _ sessions: [WorkspaceSession],
        tiles: WorkspaceTileCollection,
        runtimeStore _: WorkspaceSessionRuntimeStore,
    ) {
        let references: [(WorkspaceSession, Reference)] = sessions.compactMap { session in
            guard session.providerDescriptor.supportsCodexGoalProtocol || session.isOpenCodeSession,
                  tiles.isVisible(session.id), let threadID = session.threadID else { return nil }
            return (session, Reference(
                sessionID: session.id, accountID: session.accountID,
                historyAccountID: session.effectiveHistoryAccountID, threadID: threadID,
                workingDirectory: session.path,
            ))
        }
        visibleRunning = references.filter(\.0.providerDescriptor.supportsCodexGoalProtocol).map(\.1)
        visibleOpenCode = references.filter(\.0.isOpenCodeSession).map(\.1)
    }

    static func openCodeGoal(for session: WorkspaceSession, now: Date = Date()) -> OpenCodeGoalState? {
        guard session.isOpenCodeSession, let threadID = session.threadID,
              now.timeIntervalSince(openCodeReadAt) < 90 else { return nil }
        return openCodeGoals[Reference(
            sessionID: session.id, accountID: session.accountID,
            historyAccountID: session.effectiveHistoryAccountID, threadID: threadID,
            workingDirectory: session.path,
        )]
    }

    static func captureOpenCode(
        home: @Sendable (AccountID) -> URL = { OpenCodeSessionSupport.home(for: $0) },
    ) async {
        let references = visibleOpenCode
        let homes = references.map { home($0.accountID) }
        let readStartedAt = Date()
        let goals = await Task.detached(priority: .utility) {
            var goals: [Reference: OpenCodeGoalState] = [:]
            for (reference, home) in zip(references, homes) {
                goals[reference] = OpenCodeSessionSupport.readGoal(home: home, sessionID: reference.threadID)
            }
            return goals
        }.value
        openCodeGoals = goals.filter { visibleOpenCode.contains($0.key) }
        openCodeReadAt = readStartedAt
    }

    /// Called periodically and once more before a graceful app-server shutdown.
    @discardableResult
    public static func capture(
        sessionCommands: SessionCommandCoordinator?,
        otherActiveGoalIDs: Set<SessionID> = [],
    ) async -> Set<SessionID> {
        guard let sessionCommands else { return [] }
        let references = visibleRunning
        let previous = CockpitRunningSessionMemory.observedActiveGoals()
        var active = Set<SessionID>()
        var unknown = Set<SessionID>()
        var observations: [Observation] = []
        for reference in references {
            do {
                let readStartedAt = Date()
                let goal = try await sessionCommands.readThreadGoal(
                    accountID: reference.accountID, threadID: reference.threadID,
                )
                guard visibleRunning.contains(reference) else { continue }
                observations.append(.init(reference: reference, goal: goal, readStartedAt: readStartedAt))
                if goal?.state == .active {
                    active.insert(reference.sessionID)
                }
            } catch {
                unknown.insert(reference.sessionID)
            }
        }
        latestGoals = observations
        hasRead = true
        if let pauses = try? CockpitManualGoalPauses.receipts() {
            let held = Set(pauses.keys.compactMap(UUID.init(uuidString:)).map(SessionID.init(rawValue:)))
            CockpitRunningSessionMemory.recordObservedGoalAuthorizations(
                observations,
                running: Set(CockpitRunningSessionMemory.load().map(SessionID.init(rawValue:))),
                held: held,
            )
        }
        CockpitRunningSessionMemory.recordObservedActiveGoals(activeGoalIDs(
            verifiedActive: active, unreadable: unknown,
            previouslyActive: previous, otherActive: otherActiveGoalIDs,
        ))
        return active
    }
}

extension CockpitRootView {
    func captureVisibleNativeGoals() async {
        // Under the launch hold the remembered goals stay recorded; this read would narrow them to what runs.
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
              !recoveryDecisionGate.holdsAutomaticWork else { return }
        CockpitNativeGoalObservation.updateVisibleRunning(
            workspaceSessions, tiles: workspaceTiles, runtimeStore: runtimeStore,
        )
        let checked = Set(CockpitNativeGoalObservation.visibleRunning.map(\.sessionID))
        let supervised = Set((orchestration?.nativeGoalStatuses ?? [:])
            .filter { $0.value == "active" && !checked.contains($0.key) }.keys)
        let previous = CockpitNativeGoalObservation.latestGoals
        await CockpitNativeGoalObservation.capture(
            sessionCommands: sessionCommands, otherActiveGoalIDs: supervised,
        )
        // Each read has a new start time; only changed goals re-render the views (time-based
        // states refresh through the grid's 30-s epoch).
        if previous.map({ [$0.reference: $0.goal] }) != CockpitNativeGoalObservation.latestGoals
            .map({ [$0.reference: $0.goal] }) {
            sessionGoalUIRevision += 1
        }
        guard isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else { return }
        await orchestration?.adoptObservedNativeGoals(CockpitNativeGoalObservation.latestGoals.compactMap {
            guard let goal = $0.goal else { return nil }
            return .init(
                accountID: $0.reference.accountID, sessionID: $0.reference.sessionID,
                threadID: $0.reference.threadID, objective: goal.objective, createdAt: goal.createdAt,
            )
        })
        await refreshWorkspaceSessionTitles()
        for observation in CockpitNativeGoalObservation.latestGoals {
            let reference = observation.reference
            guard let session = windowRegistry.hotSession(for: reference.sessionID),
                  session.accountID == reference.accountID,
                  session.effectiveHistoryAccountID == reference.historyAccountID,
                  session.threadID == reference.threadID else { continue }
            CockpitManualGoalPauses.reconcile(
                session, goal: observation.goal, readStartedAt: observation.readStartedAt,
            )
            observeNativeGoalCompletion(
                session, objective: observation.goal?.objective,
                createdAt: observation.goal?.createdAt, status: observation.goal?.state.rawValue,
            )
        }
    }
}
