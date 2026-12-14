import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

/// Only a confirmed native Goal transition ends a persisted blocked episode.
@MainActor
enum CockpitStalledGoals {
    struct Read {
        let goal: CodexThreadGoalSnapshot?
    }

    /// First the project lead, then the coordinator, last the user.
    static let leadAfter: TimeInterval = 30
    static let coordinatorAfter: TimeInterval = 2 * 60
    static let userAfter: TimeInterval = 5 * 60
    /// Distinct native blocked episodes reach the user at most this often.
    static let userRepeatAfter: TimeInterval = 60 * 60
    static var userNotifiedAt: [SessionID: Date] = [:]
    static var loops = OrchestrationGoalLoop()

    static func mayNotifyUser(_ sessionID: SessionID, now: Date) -> Bool {
        userNotifiedAt[sessionID].map { now.timeIntervalSince($0) >= userRepeatAfter } ?? true
    }

    static func read(
        for session: WorkspaceSession, snapshot: OrchestrationRuntimeSnapshot?,
        observations: [CockpitNativeGoalObservation.Observation], now: Date,
    ) -> Read? {
        let independent = observations.last {
            let ref = $0.reference
            return ref.sessionID == session.id && ref.accountID == session.accountID
                && ref.historyAccountID == session.effectiveHistoryAccountID && ref.threadID == session.threadID
                && ref.workingDirectory == session.path && now.timeIntervalSince($0.readStartedAt) < 90
        }
        let native = snapshot.flatMap {
            OrchestrationCurrentSession.matches($0.identity, session)
                && now.timeIntervalSince($0.goalReadStartedAt ?? $0.capturedAt) < 90 ? $0 : nil
        }
        if let native, (native.goalReadStartedAt ?? .distantFuture) >= (independent?.readStartedAt ?? .distantPast) {
            guard let status = native.goalStatus else { return native.goal == nil ? Read(goal: nil) : nil }
            guard let state = CodexThreadGoalState(rawValue: status), let objective = native.goal,
                  let createdAt = native.nativeGoalCreatedAt else { return nil }
            return Read(goal: .init(objective: objective, state: state, tokenBudget: nil, createdAt: createdAt))
        }
        guard let independent, independent.goal == nil || independent.goal?.createdAt != nil else { return nil }
        return Read(goal: independent.goal)
    }

    /// A blocked native Goal opens its episode; a restart loop of an active goal opens one once and keeps it
    /// until progress ends the loop.
    static func episode(
        for session: WorkspaceSession, read: Read?, previous: OrchestrationGoalStall?, now: Date,
        restarts: OrchestrationRestartWatch? = nil,
    ) -> OrchestrationGoalStall? {
        guard let read else { return previous }
        guard let goal = read.goal, goal.state == .blocked else {
            guard let restarts else { return nil }
            let identity = CockpitInstructionReceipts.digest(binding(session) + ":restarts:" + restarts.source)
            return .restartLoop(
                previous: previous, watch: restarts, goalActive: read.goal?.state == .active, identity: identity,
                since: now,
            )
        }
        guard let createdAt = goal.createdAt else { return previous }
        let identity = CockpitInstructionReceipts.digest(
            binding(session) + ":" + String(createdAt) + ":" + goal.objective,
        )
        return previous?.sourceIdentity == identity ? previous : .init(sourceIdentity: identity, since: now)
    }

    static func binding(_ session: WorkspaceSession) -> String {
        let fields = [
            session.id.rawValue.uuidString, session.projectID.rawValue.uuidString,
            session.accountID.rawValue.uuidString, session.effectiveHistoryAccountID.rawValue.uuidString,
            session.threadID ?? "", session.path,
        ]
        return CockpitInstructionReceipts.digest(fields.joined(separator: "\u{0}"))
    }

    static func noteID(_ episode: OrchestrationGoalStall, lead: WorkspaceSession) -> String {
        "stalled-goal-" + episode.id.uuidString.lowercased() + "-" + binding(lead)
    }

    static func noteExists(
        _ id: String,
        inbox: DelegationInbox,
        journal: NativeInstructionJournal,
    ) async throws -> Bool {
        if try await journal.lookup("session-note:" + id) != nil {
            return true
        }
        return await Task.detached(priority: .utility) {
            inbox.pendingNotes().contains { $0.request.id == id }
        }.value
    }
}

extension CockpitRootView {
    /// The native Goal owns the episode. Thread activity, unavailable reads and app restarts cannot
    /// create another one; the existing task snapshot and native note journal retain its outcome.
    func escalateStalledGoals(now: Date = Date()) async {
        guard !recoveryDecisionGate.holdsAutomaticWork, let orchestration else { return }
        let snapshots = orchestration.nativeDisplaySnapshots(observedAfter: now.addingTimeInterval(-90))
        await pauseRepetitiveGoals(snapshots, now: now)
        var tasks: [SessionID: OrchestrationTask] = [:]
        for task in orchestration.state.tasks where !task.isArchived && task.source.kind == .nativeGoal {
            if let id = task.responsibleSession?.sessionID {
                tasks[id] = task
            }
        }
        for session in workspaceSessions where session.providerDescriptor.supportsCodexGoalProtocol {
            guard let task = tasks[session.id],
                  task.responsibleSession.map({ OrchestrationCurrentSession.matches($0, session) }) == true,
                  let read = CockpitStalledGoals.read(
                      for: session, snapshot: snapshots[session.id],
                      observations: CockpitNativeGoalObservation.latestGoals, now: now,
                  ), read.goal == nil || (read.goal?.createdAt == task.source.nativeGoalCreatedAt
                      && read.goal?.objective == task.source.goal) else { continue }
            var restarts = await observeRestarts(
                session, task: task, snapshot: snapshots[session.id], counting: read.goal?.state == .active,
            )
            let episode = CockpitStalledGoals.episode(
                for: session, read: read, previous: task.snapshot.goalStall, now: now, restarts: restarts,
            )
            guard await orchestration.recordGoalStall(episode, for: task, replacing: task.snapshot.goalStall),
                  let episode, runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true else { continue }
            noteRestartEscalation(&restarts, episode: episode, session: session)
            await escalateStalledGoal(session, task: task, episode: episode, now: now)
        }
    }

    func pauseRepetitiveGoals(_ snapshots: [SessionID: OrchestrationRuntimeSnapshot], now: Date) async {
        guard let commands = sessionCommands, let orchestration else { return }
        CockpitStalledGoals.loops.retain(Set(snapshots.values.map(\.identity)))
        for session in workspaceSessions where session.providerDescriptor.supportsCodexGoalProtocol {
            guard let snapshot = snapshots[session.id], OrchestrationCurrentSession.matches(snapshot.identity, session),
                  orchestration.canPauseGoalLoop(for: snapshot.identity),
                  let reason = CockpitStalledGoals.loops.observe(
                      snapshot, isScheduledWait: scheduledWake(for: session, now: now) != nil,
                  ),
                  let thread = session.threadID,
                  let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle, lifecycle.isRunning
            else { continue }
            let inputGeneration = lifecycle.userInputGeneration
            let authorizeBinding: @MainActor @Sendable () throws -> Void = {
                guard workspaceSessions.contains(where: { SessionGoalBinding(session).matches($0) }),
                      runtimeStore.runtime(for: session.id)?.lifecycle === lifecycle,
                      self.orchestration === orchestration, orchestration.canPauseGoalLoop(for: snapshot.identity),
                      lifecycle.userInputGeneration == inputGeneration else { throw CancellationError() }
            }
            do {
                guard let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: thread),
                      goal.state == .active, goal.createdAt == snapshot.nativeGoalCreatedAt,
                      goal.objective == snapshot.goal else { continue }
                let paused = try await commands.pauseActiveThreadGoal(
                    accountID: session.accountID, threadID: thread, expectedGoal: goal,
                ) {
                    try await authorizeBinding()
                    guard await orchestration.confirmGoalLoopPause(snapshot) else { throw CancellationError() }
                    try await authorizeBinding()
                }
                guard paused else { continue }
                await orchestration.noteInChat("\(session.project) · \(session.session): \(reason)")
                CockpitSessionNotices.post(
                    .init(kind: .stalled, title: "Zielschleife abgebrochen", body: reason),
                    sessionID: session.id,
                )
            } catch {
                CockpitOrchestrationLog.logger
                    .notice("loop pause unconfirmed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func escalateStalledGoal(
        _ session: WorkspaceSession, task: OrchestrationTask, episode: OrchestrationGoalStall, now: Date,
    ) async {
        guard let orchestration else { return }
        var episode = episode
        let minutes = Int(now.timeIntervalSince(episode.since) / 60)
        let lead = runningProjectLead(of: session.projectID).flatMap { $0.id == session.id ? nil : $0 }
        if let lead, !episode.notifiedLeads.contains(CockpitStalledGoals.binding(lead)),
           now.timeIntervalSince(episode.since) >= CockpitStalledGoals.leadAfter {
            let previous = episode
            if await notifyLeadOfStalledGoal(session, lead: lead, episode: episode, minutes: minutes) {
                episode.notifiedLeads.insert(CockpitStalledGoals.binding(lead))
                guard await orchestration.recordGoalStall(episode, for: task, replacing: previous) else { return }
            }
        }
        let coordinatorDue = lead == nil ? CockpitStalledGoals.leadAfter : CockpitStalledGoals.coordinatorAfter
        if !episode.coordinatorAsked, now.timeIntervalSince(episode.since) >= coordinatorDue,
           stalledGoalIsCurrent(session, episode: episode) {
            let previous = episode
            episode.coordinatorAsked = await orchestration.assessQuestionNow(sessionID: session.id)
            guard await orchestration.recordGoalStall(episode, for: task, replacing: previous) else { return }
        }
        if !episode.userNotified, now.timeIntervalSince(episode.since) >= CockpitStalledGoals.userAfter,
           stalledGoalIsCurrent(session, episode: episode) {
            let previous = episode
            episode.userNotified = true
            guard await orchestration.recordGoalStall(episode, for: task, replacing: previous) else { return }
            if stalledGoalIsCurrent(session, episode: episode),
               CockpitStalledGoals.mayNotifyUser(session.id, now: now) {
                CockpitStalledGoals.userNotifiedAt[session.id] = now
                notifyUserOfStalledGoal(session, minutes: minutes, episode: episode)
            }
        }
    }

    private func stalledGoalIsCurrent(_ session: WorkspaceSession, episode: OrchestrationGoalStall) -> Bool {
        let now = Date()
        guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
              let current = windowRegistry.hotSession(for: session.id),
              CockpitStalledGoals.binding(current) == CockpitStalledGoals.binding(session),
              let read = CockpitStalledGoals.read(
                  for: session,
                  snapshot: orchestration?
                      .nativeDisplaySnapshots(observedAfter: now.addingTimeInterval(-90))[session.id],
                  observations: CockpitNativeGoalObservation.latestGoals, now: now,
              ) else { return false }
        return CockpitStalledGoals.episode(
            for: session, read: read, previous: episode, now: now,
            restarts: CockpitStalledGoals.restartWatch(session.id),
        ) == episode
    }

    /// The banner says only what really happened: the coordinator may not have been reachable.
    private func notifyUserOfStalledGoal(_ session: WorkspaceSession, minutes: Int, episode: OrchestrationGoalStall) {
        let body = episode.coordinatorAsked ? String(
            localized: """
            \(session.session) steht seit \(minutes) Minuten still; Lead und Orchestrator haben es \
            nicht gelöst.
            """,
            bundle: .main,
        ) : String(
            localized: "\(session.session) steht seit \(minutes) Minuten still; der Orchestrator war nicht erreichbar.",
            bundle: .main,
        )
        let title = episode.restartsWithoutProgress == nil
            ? String(localized: "\(session.project): Goal blockiert", bundle: .main)
            : String(localized: "\(session.project): Neustarts ohne Fortschritt", bundle: .main)
        CockpitSessionNotices.post(.init(kind: .stalled, title: title, body: body), sessionID: session.id)
    }

    private func notifyLeadOfStalledGoal(
        _ session: WorkspaceSession, lead: WorkspaceSession, episode: OrchestrationGoalStall, minutes: Int,
    ) async -> Bool {
        let id = CockpitStalledGoals.noteID(episode, lead: lead)
        let inbox = DelegationInbox.standard
        do {
            if try await CockpitStalledGoals.noteExists(id, inbox: inbox, journal: .shared) {
                return true
            }
        } catch { return false }
        guard stalledGoalIsCurrent(session, episode: episode),
              runningProjectLead(of: session.projectID).map({ CockpitStalledGoals.binding($0) })
              == CockpitStalledGoals.binding(lead)
        else { return false }
        let note = SessionNoteRequest(
            id: id,
            senderID: session.id.rawValue.uuidString, targetID: lead.id.rawValue.uuidString,
            text: episode.restartsWithoutProgress.map { restarts in
                String(
                    localized: """
                    [Cockpit] \(session.session) wurde \(restarts)-mal ohne Fortschritt (keine neue Ausgabe, kein \
                    Toolergebnis, kein Commit) neu gestartet. Als Projekt-Lead: prüfe, warum sie nicht vorankommt.
                    """,
                    bundle: .main,
                )
            } ?? String(
                localized: """
                [Cockpit] Das Goal von \(session.session) steht seit \(minutes) Minuten auf blocked. Als Projekt-Lead: \
                prüfe den Blocker und löse ihn, gib der Session den nächsten Schritt oder melde ihn mit Owner dem \
                Orchestrator.
                """,
                bundle: .main,
            ),
            hints: .init(
                sessionID: session.id.rawValue.uuidString, processAncestors: [],
                accountID: session.accountID.rawValue.uuidString, workingDirectory: session.path,
            ),
        )
        return (try? inbox.submit(note)) != nil
    }
}
