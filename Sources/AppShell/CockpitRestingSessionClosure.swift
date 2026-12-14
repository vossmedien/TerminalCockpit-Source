import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature
import ReleaseChannelFeature

/// Tiles without a worker contract that only rest (user decision 27.10.2026: many finished and orphaned
/// tiles stayed open): a session whose work is done closes after the configured close delay, one that
/// was opened but never got any input closes after `orphanAfter`. Workers keep their accepted contract
/// (`CockpitFinishedWorkerClosure`; without a lead decision `CockpitUnansweredWorkers`), goal-less turns
/// their own entry (`CockpitGoallessFinish`); leads, the orchestrator, focused tiles, questions, drafts
/// and running work never close here. The rest is counted in memory from the first time this window
/// saw it, so after a restart it starts anew.
@MainActor
enum CockpitRestingSessions {
    enum Kind: Equatable {
        case finished
        case orphan
    }

    struct Entry: Equatable {
        let kind: Kind
        var since: Date
    }

    /// An opened tile that never got input and stayed idle this long is orphaned. Two hours: a tile
    /// opened for later survives a meeting or a lunch break, a forgotten one does not linger for days.
    static let orphanAfter: TimeInterval = 2 * 60 * 60
    private(set) static var entries: [SessionID: Entry] = [:]

    /// Done is finished work; an idle tile without any input ever is an orphan; everything else works,
    /// waits or holds a conversation and is no candidate.
    static func kind(status: SessionStatus, hadInput: Bool) -> Kind? {
        if status == .done {
            return .finished
        }
        return status == .ready && !hadInput ? .orphan : nil
    }

    /// Another kind, a focus or an input after the rest began restarts it; no kind ends it.
    static func observe(_ id: SessionID, kind: Kind?, lastInput: Date?, focused: Bool, now: Date = Date()) {
        guard let kind else {
            entries[id] = nil
            return
        }
        var entry = entries[id].flatMap { $0.kind == kind ? $0 : nil } ?? Entry(kind: kind, since: now)
        if focused || lastInput.map({ $0 > entry.since }) == true {
            entry.since = now
        }
        entries[id] = entry
    }

    static func due(now: Date = Date(), closeDelay: TimeInterval) -> [(SessionID, Kind)] {
        guard closeDelay.isFinite, closeDelay >= 0 else { return [] }
        return entries.compactMap { id, entry in
            let delay = entry.kind == .finished ? closeDelay : orphanAfter
            return now.timeIntervalSince(entry.since) >= delay ? (id, entry.kind) : nil
        }.sorted { $0.0.rawValue.uuidString < $1.0.rawValue.uuidString }
    }

    /// A native turn read that found no turn, message, goal or user turn at all.
    static func showsNoTurn(_ snapshot: OrchestrationRuntimeSnapshot?) -> Bool {
        guard let snapshot, snapshot.turnListRead else { return false }
        return snapshot.activeTurnID == nil && snapshot.latestCompletedTurnID == nil
            && snapshot.lastCompletedTurnID == nil && snapshot.recentMessages.isEmpty
            && snapshot.lastUserTurnAt == nil && snapshot.goal == nil
    }

    static func retain(_ ids: Set<SessionID>) {
        entries = entries.filter { ids.contains($0.key) }
    }

    static func clear(_ id: SessionID) {
        entries[id] = nil
    }

    /// The completion a resting tile leaves behind; its ID is the session's and the rest's start.
    static func record(_ session: WorkspaceSession, kind: Kind, goal: String?, since: Date, now: Date)
        -> WorkerCompletionRecord {
        let orphan = kind == .orphan
        var record = WorkerCompletionRecord(
            id: "session-\(session.id.rawValue.uuidString)-\(Int(since.timeIntervalSince1970))",
            project: session.project, title: session.session, result: orphan ? .aborted : .success,
            summary: orphan ? "Gestartet, aber nie benutzt." : (goal.map { "Ziel erreicht: \($0)" } ?? "Fertig."),
            origin: "session", endedAt: since, closedAt: now,
            closeReason: orphan ? "verwaist" : "Fertig; Schließfrist abgelaufen",
        )
        record.projectID = session.projectID
        record.goal = goal
        record.provider = CockpitInventory.provider(session)
        record.model = session.model
        record.effort = session.reasoning
        record.account = session.account
        record.sessionID = session.id
        record.threadID = session.threadID
        record.workingDirectory = session.path
        return record
    }
}

extension CockpitRootView {
    /// Inputs of any sender count: a delivered message ends an orphan for good. Statuses come from the
    /// supplied facts: `sessionStatus(for:)` rebuilds them for the whole workspace on every call. A tile
    /// put to sleep for resources keeps its rest: the sleep itself proved it idle.
    func updateRestingSessions(_ facts: CockpitSessionPresentationFacts) {
        CockpitRestingSessions.retain(Set(workspaceSessions.map(\.id)))
        for session in workspaceSessions {
            let id = session.id
            guard restingCandidate(session), let signals = facts.signals[id] else {
                CockpitRestingSessions.observe(id, kind: nil, lastInput: nil, focused: false)
                continue
            }
            let status = SessionStatus.resolve(signals), lastInput = lastWorkerInput(id)
            let kind = status == .sleeping ? CockpitRestingSessions.entries[id]?.kind
                : CockpitRestingSessions.kind(status: status, hadInput: hadInput(session, lastInput: lastInput))
            CockpitRestingSessions.observe(
                id, kind: kind, lastInput: lastInput,
                focused: appearsActive && (focusedSessionID == id.rawValue || selectedSessionID == id.rawValue),
            )
        }
    }

    /// No worker of a lead or an external agent, no lead or orchestrator, no tile with own workers.
    private func restingCandidate(_ session: WorkspaceSession) -> Bool {
        let links = CockpitWorkerLinks.shared.links
        return workspaceTiles.isVisible(session.id) && links[session.id] == nil
            && !links.values.contains { $0.parent == session.id }
            && CockpitRemovedWorktrees.delegationID(ofWorktree: session.path) == nil
            && !CockpitGoallessFinish.isFinished(session.id) && !CockpitGoalFreeRoles.refuses(session.id)
            && orchestration?.projectLeadClosureRole(projectID: session.projectID, sessionID: session.id) == .nonLead
    }

    /// Claude's user turns are in `lastInput` once its transcript was read, and the close reads the
    /// transcript itself again. A Codex tile gets its idle thread at launch, so only a native turn read
    /// without any turn proves it unused; without that read it counts as used.
    private func hadInput(_ session: WorkspaceSession, lastInput: Date?) -> Bool {
        guard lastInput == nil else { return true }
        return !session.isClaudeSession && session.threadID != nil
            && !CockpitRestingSessions.showsNoTurn(orchestration?.liveSnapshots[session.id])
    }

    func closeRestingSessions() async {
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else { return }
        let delay = (orchestration?.state.settings ?? .init()).workerCloseDelay
        for (id, kind) in CockpitRestingSessions.due(closeDelay: delay) {
            guard let session = workspaceSessions.first(where: { $0.id == id }),
                  let since = CockpitRestingSessions.entries[id]?.since, restingMayClose(session, kind: kind)
            else { continue }
            do {
                try await CockpitTypingLock.tryRun(id) {
                    guard restingMayClose(session, kind: kind, holdingTypingLock: true),
                          let goal = try await restConfirmed(session, kind: kind),
                          restingMayClose(session, kind: kind, holdingTypingLock: true) else { return }
                    let record = CockpitRestingSessions.record(
                        session, kind: kind, goal: goal.isEmpty ? nil : goal, since: since, now: Date(),
                    )
                    try await closeSessionTile(session, automatic: true, sessionRecord: record)
                    CockpitRestingSessions.clear(id)
                    CockpitOrchestrationLog.logger.notice(
                        "resting tile closed: \(id.rawValue, privacy: .public) \(record.closeReason, privacy: .public)",
                    )
                }
            } catch {
                CockpitOrchestrationLog.logger.notice("resting session remains open: \(id.rawValue, privacy: .public)")
            }
        }
    }

    /// A sleeping tile closes from the rest it had before; its process is already stopped.
    private func restingMayClose(_ session: WorkspaceSession, kind: Kind, holdingTypingLock: Bool = false) -> Bool {
        let status = sessionStatus(for: session)
        let sleeping = status == .sleeping && CockpitRestingSessions.entries[session.id]?.kind == kind
        guard restingCandidate(session), sleeping || CockpitRestingSessions.kind(
            status: status, hadInput: hadInput(session, lastInput: lastWorkerInput(session.id)),
        ) == kind else { return false }
        return mayCloseFinishedWorker(
            session, link: nil, holdingTypingLock: holdingTypingLock, status: sleeping ? .stopped : status,
        ) && (sleeping || canDeactivateSession(
            session, status: status, holdingTypingLock: holdingTypingLock, includesClaude: true,
        ))
    }

    private typealias Kind = CockpitRestingSessions.Kind

    /// A fresh read of the original: finished work ended with nothing running, an orphan has no turn
    /// at all. Returns the reached goal ("" without one); nil keeps the tile, as does a failed read.
    private func restConfirmed(_ session: WorkspaceSession, kind: Kind) async throws -> String? {
        guard session.isClaudeSession else {
            if kind == .orphan {
                return session.threadID == nil
                    || CockpitRestingSessions.showsNoTurn(orchestration?.liveSnapshots[session.id]) ? "" : nil
            }
            // Resource sleep already proved the original idle and stopped it; nothing ran since.
            if sessionStatus(for: session) == .sleeping {
                return ""
            }
            return try await verifiedSessionIdle(session) ? "" : nil
        }
        guard let conversation = session.threadID.flatMap(UUID.init(uuidString:)) else {
            return kind == .orphan ? "" : nil
        }
        let directory = URL(fileURLWithPath: session.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        let start = runtimeStore.runtime(for: session.id)?.lifecycle.processIdentifier
            .flatMap(ProcessAncestry.startDate(of:))
        let orphan = kind == .orphan, owner = session.id.rawValue.uuidString
        return await Task.detached(priority: .utility) {
            let transcript = ClaudeTranscript.read(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
                tailBytes: 1_000_000,
            )
            guard !orphan else {
                // A tail that does not reach the start may hide an early turn.
                guard transcript?.isTailTruncated != true else { return nil }
                return transcript?.messages.contains { $0.role == .user } == true ? nil : ""
            }
            let url = ClaudeTranscriptStore.transcriptURL(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
            )
            let background = ClaudeBackgroundWorkReader.shared.read(
                transcript: url, processStart: start, owner: owner,
            )
            guard let transcript, transcript.confirmedSleepCompletion(backgroundWork: background) != nil
            else { return nil }
            return transcript.achievedGoal ?? ""
        }.value
    }
}
