import AutomationDomain
import CoreDomain
import Foundation

/// Notices when work of a session ends: its goal became done while it worked, or all of its
/// subagents finished. Subagents count by how many run, not by the status word: the main agent
/// taking a turn while they run ends none of them. The first look only records; later looks
/// compare with it. A goal that shows up as done without work before it (its status loading after
/// a launch) is no finish. Right after a launch resumed sessions look busy while Claude writes its
/// resume records; nothing that ends within `warmUp` of the first look counts either.
struct SessionFinishTracker {
    enum Finish: Equatable {
        case goal(SessionID)
        case subagents(SessionID, count: Int)
    }

    /// One session at one look: its shared status and how many of its subagents run, nil while
    /// its work is unknown.
    struct Look: Equatable {
        var status: SessionStatus
        var subagents: Int?

        init(_ status: SessionStatus, subagents: Int? = 0) {
            self.status = status
            self.subagents = subagents
        }
    }

    var warmUp: TimeInterval = 0
    private var last: [SessionID: SessionStatus] = [:]
    /// Running subagents at the last look that knew them.
    private var running: [SessionID: Int] = [:]
    /// Subagents that ended since the session's subagents last all finished.
    private var ended: [SessionID: Int] = [:]
    /// A subagent batch already has its own finish notice; its settling main turn is not another finish.
    private var suppressNextReadyFinish = Set<SessionID>()
    private var firstLook: Date?

    mutating func observe(_ current: [SessionID: Look], now date: Date = Date()) -> [Finish] {
        defer { last = current.mapValues(\.status) }
        let firstLook = firstLook ?? date
        self.firstLook = firstLook
        let counts = date.timeIntervalSince(firstLook) >= warmUp
        // One string per key, not two per comparison: the sort ran every loop tick for every tile.
        let ordered = current.keys.map { ($0.rawValue.uuidString, $0) }.sorted { $0.0 < $1.0 }.map(\.1)
        return ordered.flatMap { id -> [Finish] in
            guard let look = current[id] else { return [] }
            let goalDone = look.status == .done && last[id]?.isBusy == true
            let goalLessTurnDone = look.status == .ready && last[id] == .working
                && !suppressNextReadyFinish.contains(id)
            let finish = subagentFinish(id, look: look, counts: counts)
            if finish != nil {
                suppressNextReadyFinish.insert(id)
            }
            if look.status == .ready {
                suppressNextReadyFinish.remove(id)
            }
            return (counts && (goalDone || goalLessTurnDone) ? [.goal(id)] : []) + [finish].compactMap(\.self)
        }
    }

    /// Fewer subagents run: those ended. Once none runs they all finished, unless the session
    /// failed or stopped, which ended them. Unknown work changes nothing.
    private mutating func subagentFinish(_ id: SessionID, look: Look, counts: Bool) -> Finish? {
        guard let now = look.subagents, look.status != .checking else { return nil }
        let before = running[id] ?? now
        running[id] = now
        if look.status == .failed || look.status == .stopped || !counts {
            ended[id] = nil
            return nil
        }
        if now < before {
            ended[id, default: 0] += before - now
        }
        guard now == 0, let count = ended.removeValue(forKey: id), count > 0 else { return nil }
        return .subagents(id, count: count)
    }
}

extension CockpitRootView {
    /// Records finished work in the timeline, so a finish can be traced later.
    func noteFinishedWork() {
        withdrawSeenSessionNotices()
        noteNativeGoalCompletions()
        noteWorkerResultCompletions()
        let sessions = workspaceSessions
        let facts = sessionPresentationFacts()
        updateGoallessFinishes(facts)
        updateRestingSessions(facts)
        let looks = Dictionary(uniqueKeysWithValues: sessions.map { session in
            let signals = facts.signals[session.id] ?? .init(activity: .idle, workUnknown: true)
            return (session.id, SessionFinishTracker.Look(
                .resolve(signals), subagents: signals.workUnknown ? nil : signals.activeSubagents,
            ))
        })
        let focused = appearsActive
            ? focusedSessionID.flatMap(SessionID.init(rawValue:))
            : nil
        CockpitSessionResults.shared.observe(looks.mapValues(\.status), focused: focused)
        let finishes = CockpitFinishedWork.tracker.observe(looks)
        guard !finishes.isEmpty else { return }
        for finish in finishes {
            let text: String
            switch finish {
            case let .goal(id):
                guard let session = sessions.first(where: { $0.id == id }) else { continue }
                // Codex's native Goal has its own precise completion marker. A goal-less turn
                // settles at ready and receives the same focused, durable presentation.
                guard session.isClaudeSession || looks[id]?.status == .ready else { continue }
                // Ready after a note, while the user still owes the session an answer: not finished, and
                // the completion would close that question in the Inbox (`InboxHygiene.supersedeQuestions`).
                guard looks[id]?.status != .ready || !questionCenter.owesAnswer(to: id) else { continue }
                announceCompletion(session, marker: finishedGoalMarker(id), objective: nil)
                if looks[id]?.status == .ready {
                    recordGoallessFinish(session)
                }
                continue
            case let .subagents(id, count):
                guard let name = sessionName(id, in: sessions) else { continue }
                text = String(localized: "**Fertig** · \(name): \(count) Subagenten abgeschlossen", bundle: .main)
            }
            if let orchestration {
                Task { await orchestration.noteInChat(text) }
            }
        }
    }
}

private func sessionName(_ id: SessionID, in sessions: [WorkspaceSession]) -> String? {
    sessions.first { $0.id == id }.map { "\($0.project) · \($0.session)" }
}

@MainActor
enum CockpitFinishedWork {
    static var tracker = SessionFinishTracker(warmUp: 150)
    static var nativeTracker = NativeGoalFinishTracker()
    static var completions: [InboxEvent] = [] {
        didSet { CockpitInboxWake.shared.signal() }
    }

    static var pendingAnnouncements: [CompletionAnnouncement] = []
    static var reportedWorkers: [SessionID: Bool] = [:]
    static let presentation = CompletionPresentationGate()
}

/// Goals whose finish went into the chat, kept across restarts: a session that worked on after its
/// goal and rested again reported the same goal five times (Location Guru, 30.09.2026).
@MainActor
enum CockpitFinishedGoals {
    static let key = "cockpit.finished-goals.noted"

    static func admit(_ marker: String, defaults: UserDefaults = .cockpit) -> Bool {
        var noted = defaults.stringArray(forKey: key) ?? []
        guard !noted.contains(marker) else { return false }
        noted.append(marker)
        defaults.set(Array(noted.suffix(200)), forKey: key)
        return true
    }

    /// The session and the goal it reached; a goal of unknown wording counts once a day.
    static func marker(session: SessionID, goal: String?, now: Date = Date()) -> String {
        let wording = goal.map { CockpitNotificationLedger.fingerprint(of: $0) } ?? ""
        let day = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: now)
        let key = wording.isEmpty ? "day:\(day.year ?? 0)-\(day.month ?? 0)-\(day.day ?? 0)" : wording
        return session.rawValue.uuidString + "|" + key
    }
}

extension CockpitRootView {
    /// Claude's own goal, else the goal of the coordinator's task for the session.
    func finishedGoalMarker(_ id: SessionID) -> String {
        let task = orchestration?.state.tasks.first { !$0.isArchived && $0.responsibleSession?.sessionID == id }
        let goal = ClaudeActivityMonitor.shared.attention[id]?.achievedGoal
            ?? task.flatMap { $0.source.goal.isEmpty ? nil : $0.source.goal }
        return CockpitFinishedGoals.marker(session: id, goal: goal)
    }
}
