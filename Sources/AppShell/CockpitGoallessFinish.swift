import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import ReleaseChannelFeature

/// A turn that ended without a goal is finished work: the tile shows „fertig" instead of „bereit"
/// until the session works, asks or receives input again, and closes after the configured delay
/// from the finish, or from its first focus when that came later (user decision 26.10.2026, as for
/// workers: before 27.10. it waited for a focus and unseen tiles stayed). Kept in memory only: after a
/// restart the tile shows „bereit" again and stays open, which loses no work.
@MainActor
enum CockpitGoallessFinish {
    struct Entry: Equatable {
        let finishedAt: Date
        var firstFocusAt: Date?
    }

    static let closeDelay: TimeInterval = 30 * 60
    /// An input of the session facts (`CockpitSessionFactsInputs`).
    private(set) static var entries: [SessionID: Entry] = [:] {
        didSet { CockpitSessionFactsInputs.changed(oldValue, entries) }
    }

    static func record(_ id: SessionID, at date: Date = Date()) {
        entries[id] = Entry(finishedAt: date)
    }

    static func isFinished(_ id: SessionID) -> Bool {
        entries[id] != nil
    }

    /// Any activity or input after the finish ends it; the first focus starts the close delay.
    static func update(
        _ id: SessionID, activity: SidebarSessionActivity, lastInput: Date?, focused: Bool, now: Date = Date(),
    ) {
        guard var entry = entries[id] else { return }
        if activity != .idle || lastInput.map({ $0 > entry.finishedAt }) == true {
            entries[id] = nil
            return
        }
        if focused, entry.firstFocusAt == nil {
            entry.firstFocusAt = now
            entries[id] = entry
        }
    }

    static func due(now: Date = Date(), delay: TimeInterval = closeDelay) -> [SessionID] {
        guard delay.isFinite, delay >= 0 else { return [] }
        return entries.compactMap { id, entry in
            now.timeIntervalSince(max(entry.finishedAt, entry.firstFocusAt ?? entry.finishedAt)) >= delay ? id : nil
        }
    }

    static func retain(_ ids: Set<SessionID>) {
        entries = entries.filter { ids.contains($0.key) }
    }

    static func clear(_ id: SessionID) {
        entries[id] = nil
    }

    /// Why a session shows „fertig": its own goal, or a finished turn without one.
    static func explanation(_ id: SessionID, goalComplete: Bool, closeMinutes: Int = 30) -> String? {
        if isFinished(id) {
            return String(
                localized: "Aufgabe ohne Goal abgeschlossen; schließt \(closeMinutes) Minuten nach dem Abschluss.",
                bundle: .main,
            )
        }
        return goalComplete ? String(localized: "Ziel als erreicht gemeldet.", bundle: .main) : nil
    }
}

extension CockpitRootView {
    /// Leads stay available, workers close through their accepted contract, sessions with a Goal or
    /// with workers of their own wait for those; only plain goal-less turns finish here.
    func recordGoallessFinish(_ session: WorkspaceSession) {
        guard orchestration?.projectLeadClosureRole(projectID: session.projectID, sessionID: session.id) == .nonLead,
              orchestration?.nativeGoalStatuses[session.id] == nil, CockpitClaudeGoals.goal(for: session.id) == nil,
              !ownsWorkers(session.id) else { return }
        CockpitGoallessFinish.record(session.id)
    }

    private func ownsWorkers(_ id: SessionID) -> Bool {
        CockpitWorkerLinks.shared.links[id] != nil || CockpitWorkerLinks.shared.links.values
            .contains { $0.parent == id }
    }

    func updateGoallessFinishes(_ facts: CockpitSessionPresentationFacts) {
        CockpitGoallessFinish.retain(Set(workspaceSessions.map(\.id)))
        for id in CockpitGoallessFinish.entries.keys {
            CockpitGoallessFinish.update(
                id, activity: facts.signals[id]?.activity ?? .idle, lastInput: sessionInputAt(id),
                focused: appearsActive && focusedSessionID == id.rawValue,
            )
        }
    }

    /// Local preflight under the typing lock: the same guards as resource sleep, plus the tile in view.
    private func closeableGoallessFinish(_ session: WorkspaceSession) -> Bool {
        CockpitGoallessFinish.isFinished(session.id) && !ownsWorkers(session.id)
            && focusedSessionID != session.id.rawValue && selectedSessionID != session.id.rawValue
            && !isReopenedWorkerProtected(session, link: nil)
            && sleepProtection(session, holdingTypingLock: true).blockers.isEmpty
            && canDeactivateSession(session, holdingTypingLock: true, includesClaude: true)
    }

    /// A fresh read of the original: Codex's native thread, Claude's transcript (ended turn, no Goal,
    /// no background work). A failed read never counts as finished.
    private func finishedTurnConfirmed(_ session: WorkspaceSession) async throws -> Bool {
        guard session.isClaudeSession else {
            return try await verifiedSessionIdle(session, allowsCompletedGoal: false)
        }
        let start = runtimeStore.runtime(for: session.id)?.lifecycle.processIdentifier
            .flatMap(ProcessAncestry.startDate(of:))
        _ = try await readClaudeSleepCompletion(session, processStart: start)
        return true
    }

    /// Uses the same configured close delay as completed Goals and workers, never the tile in view.
    func closeGoallessFinishedTiles() async {
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else { return }
        let delay = (orchestration?.state.settings ?? .init()).workerCloseDelay
        for id in CockpitGoallessFinish.due(delay: delay) {
            guard let session = workspaceSessions.first(where: { $0.id == id }),
                  selectedSessionID != id.rawValue, focusedSessionID != id.rawValue,
                  canDeactivateSession(session, includesClaude: true) else { continue }
            do {
                try await CockpitTypingLock.tryRun(id) {
                    guard closeableGoallessFinish(session),
                          try await finishedTurnConfirmed(session), closeableGoallessFinish(session)
                    else { return }
                    let record = CockpitRestingSessions.record(
                        session, kind: .finished, goal: nil,
                        since: CockpitGoallessFinish.entries[id]?.finishedAt ?? Date(), now: Date(),
                    )
                    try await closeSessionTile(session, automatic: true, sessionRecord: record)
                    CockpitGoallessFinish.clear(id)
                    CockpitOrchestrationLog.logger.notice(
                        "finished session closed after configured focus delay: \(id.rawValue, privacy: .public)",
                    )
                }
            } catch {
                CockpitOrchestrationLog.logger.notice(
                    "finished session remains open: \(id.rawValue, privacy: .public)",
                )
            }
        }
    }
}
