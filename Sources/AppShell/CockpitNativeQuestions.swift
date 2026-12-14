import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import ReleaseChannelFeature

/// Read-only observations bound to the current native process, account and thread.
@MainActor
enum CockpitNativeQuestions {
    struct Entry {
        let target: NativeInstructionTarget
        let historyAccountID: AccountID
        let runtimeID: ObjectIdentifier
        let processIdentifier: Int32
        let snapshot: CodexNativeWaitingSnapshot
        /// Presentation ordering only: a slow read cannot supersede a newer native status read.
        var readStartedAt: Date?
    }

    /// An input of the session facts (`CockpitSessionFactsInputs`); not Equatable, so every write counts.
    static var entries: [SessionID: Entry] = [:] {
        didSet { CockpitSessionFactsInputs.changed() }
    }

    static var liveEntries: [SessionID: Entry] = [:]
    struct Watch {
        let id: UUID
        let session: WorkspaceSession
        let processIdentifier: Int32
        let runtimeID: ObjectIdentifier
        let task: Task<Void, Never>

        func matches(_ current: WorkspaceSession, runtime: WorkspaceSessionRuntime, pid: Int32) -> Bool {
            processIdentifier == pid && runtimeID == ObjectIdentifier(runtime)
                && session.accountID == current.accountID && session.threadID == current.threadID
                && session.effectiveHistoryAccountID == current.effectiveHistoryAccountID
                && session.projectID == current.projectID && session.path == current.path
                && session.permissions == current.permissions
        }
    }

    struct Connection {
        let session: WorkspaceSession
        let transport: CodexNativeSessionConnection
    }

    static var connections: [SessionID: Connection] = [:]
    static var watches: [SessionID: Watch] = [:]
    static var cursor = 0
    static let freshness: TimeInterval = 30
    static let displayFreshness: TimeInterval = 90

    struct PresentationActivity: Equatable {
        var status: String?
        var hasActiveTurn: Bool?
        var hasEvidence = false
    }

    /// Display chooses the newest bound observation, not a preferred reader. Answer and close
    /// authority still use `entry` and their existing freshness/identity checks.
    static func presentationActivity(
        for session: WorkspaceSession, runtime: WorkspaceSessionRuntime?,
        coordinator: OrchestrationRuntimeSnapshot? = nil, now: Date = CockpitFactsClock.now,
    ) -> PresentationActivity {
        var selected: (value: PresentationActivity, at: Date)?
        if let coordinator, OrchestrationCurrentSession.matches(coordinator.identity, session),
           CockpitFactsClock.within(displayFreshness, of: coordinator.capturedAt, now: now, includesFuture: false) {
            selected = (.init(
                status: coordinator.status,
                hasActiveTurn: SidebarSessionActivity.nativeTurnEvidence(
                    status: coordinator.status, activeTurnID: coordinator.activeTurnID,
                    turnListRead: coordinator.turnListRead,
                ),
                hasEvidence: coordinator.turnListRead
                    || ["active", "idle", "waitingOnApproval", "waitingOnUserInput"].contains(coordinator.status),
            ), coordinator.goalReadStartedAt ?? coordinator.capturedAt)
        }
        guard let entry = displayEntry(for: session, runtime: runtime, now: now) else {
            return selected?.value ?? .init()
        }
        let value = presentationActivity(entry.snapshot)
        let observedAt = entry.readStartedAt ?? entry.snapshot.capturedAt
        guard value.hasEvidence, CockpitFactsClock.within(.infinity, of: observedAt, now: now, includesFuture: false),
              selected.map({ !$0.value.hasEvidence || $0.at <= observedAt }) ?? true
        else { return selected?.value ?? .init() }
        return value
    }

    private static func presentationActivity(_ snapshot: CodexNativeWaitingSnapshot) -> PresentationActivity {
        let turn: Bool? = if snapshot.activeTurnID != nil {
            true
        } else if snapshot.hasTurnActivityEvidence, snapshot.nativeThreadStatus != .active {
            false
        } else {
            nil
        }
        return .init(
            status: snapshot.pending?.status.rawValue ?? snapshot.nativeThreadStatus?.rawValue
                ?? turn.map { $0 ? "active" : "idle" },
            hasActiveTurn: turn,
            hasEvidence: snapshot.hasTurnActivityEvidence || snapshot.pending != nil,
        )
    }

    /// Display status shares orchestration's observation window, not question answer authority.
    static func threadStatus(
        for session: WorkspaceSession, runtime: WorkspaceSessionRuntime?, now: Date = Date(),
    ) -> String? {
        displayEntry(for: session, runtime: runtime, now: now)?.snapshot.nativeThreadStatus?.rawValue
    }

    static func entry(
        for session: WorkspaceSession, runtime: WorkspaceSessionRuntime?, now: Date = Date(),
    ) -> Entry? {
        current(entries[session.id], for: session, runtime: runtime, now: now)
    }

    /// A native `notLoaded`/`unknown` value alone is not a usable session-state receipt.
    /// A current turn lifecycle or a pending native request makes it suitable for display.
    static func hasThreadActivityEvidence(
        for session: WorkspaceSession, runtime: WorkspaceSessionRuntime?, now: Date = Date(),
    ) -> Bool {
        guard let entry = displayEntry(for: session, runtime: runtime, now: now) else { return false }
        return entry.snapshot.hasTurnActivityEvidence || entry.snapshot.pending != nil
    }

    /// An ended rollout turn is explicit idle evidence even when thread/read says notLoaded.
    static func activeTurnEvidence(
        for session: WorkspaceSession, runtime: WorkspaceSessionRuntime?, now: Date = Date(),
    ) -> Bool? {
        guard let entry = displayEntry(for: session, runtime: runtime, now: now),
              entry.snapshot.hasTurnActivityEvidence else { return nil }
        if entry.snapshot.activeTurnID != nil {
            return true
        }
        // A loaded active thread can omit the turn ID in this adapter's snapshot.
        return entry.snapshot.nativeThreadStatus == .active ? nil : false
    }

    static func liveEntry(
        for session: WorkspaceSession, runtime: WorkspaceSessionRuntime?, now: Date = Date(),
    ) -> Entry? {
        // Continuous connection events retain presentation until closure or stream termination.
        // Answer dispatch still requires a fresh adapter read and an exact expected native turn.
        guard let watch = watches[session.id], let entry = liveEntries[session.id],
              watch.processIdentifier == entry.processIdentifier, watch.runtimeID == entry.runtimeID else { return nil }
        return current(entry, for: session, runtime: runtime, now: now, checkAge: false)
    }

    private static func displayEntry(
        for session: WorkspaceSession, runtime: WorkspaceSessionRuntime?, now: Date,
    ) -> Entry? {
        guard let entry = current(entries[session.id], for: session, runtime: runtime, now: now, checkAge: false),
              CockpitFactsClock.within(displayFreshness, of: entry.snapshot.capturedAt, now: now, includesFuture: false)
        else { return nil }
        return entry
    }

    private static func current(
        _ entry: Entry?, for session: WorkspaceSession, runtime: WorkspaceSessionRuntime?, now: Date,
        checkAge: Bool = true,
    ) -> Entry? {
        guard let runtime, runtime.lifecycle.isRunning, let entry,
              entry.runtimeID == ObjectIdentifier(runtime),
              entry.processIdentifier == runtime.lifecycle.processIdentifier,
              matches(session: session, target: entry.target, historyAccountID: entry.historyAccountID),
              entry.snapshot.threadID == session.threadID,
              !checkAge || (now.timeIntervalSince(entry.snapshot.capturedAt) >= 0
                  && now.timeIntervalSince(entry.snapshot.capturedAt) <= freshness) else { return nil }
        return entry
    }

    static func matches(
        session: WorkspaceSession, target: NativeInstructionTarget, historyAccountID: AccountID,
    ) -> Bool {
        target.sessionID == session.id && target.projectID == session.projectID
            && target.accountID == session.accountID && target.threadID == session.threadID
            && historyAccountID == session.effectiveHistoryAccountID
    }
}

extension CockpitRootView {
    func rememberNativeQuestionConnection(
        _ connection: OrchestrationTerminalConnection,
        for session: WorkspaceSession,
    ) {
        CockpitPersistentTerminals.noteConnection(connection, for: session)
        CockpitNativeQuestions.connections[session.id] = .init(session: session, transport: .init(connection))
    }

    func refreshNativeQuestions() async {
        guard isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating, let sessionCommands else { return }
        let sessions = workspaceSessions.filter {
            !$0.isClaudeSession && $0.threadID != nil && runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true
        }
        let sessionIDs = Set(workspaceSessions.map(\.id))
        CockpitNativeQuestions.connections = CockpitNativeQuestions.connections.filter { sessionIDs.contains($0.key) }
        let liveIDs = Set(sessions.map(\.id))
        // Assign only what the filter removed: every write invalidates the session facts.
        let kept = CockpitNativeQuestions.entries.filter { liveIDs.contains($0.key) }
        if kept.count != CockpitNativeQuestions.entries.count {
            CockpitNativeQuestions.entries = kept
        }
        for (id, watch) in CockpitNativeQuestions.watches where !liveIDs.contains(id) {
            watch.task.cancel()
            CockpitNativeQuestions.watches[id] = nil
            CockpitNativeQuestions.liveEntries[id] = nil
        }
        guard !sessions.isEmpty else { return }
        for session in sessions {
            await observeNativeQuestions(session, commands: sessionCommands)
        }
        let count = min(4, sessions.count)
        let start = CockpitNativeQuestions.cursor % sessions.count
        CockpitNativeQuestions.cursor = (start + count) % sessions.count
        for offset in 0 ..< count {
            let session = sessions[(start + offset) % sessions.count]
            await readNativeQuestion(session, commands: sessionCommands)
        }
    }
}

/// AppShell composes the native connection without exporting transport capabilities into UI state.
extension CodexNativeSessionConnection {
    init(_ connection: OrchestrationTerminalConnection, sessionID: SessionID? = nil) {
        self.init(
            arguments: connection.arguments,
            environment: connection.environment,
            runtimeIdentifier: connection.runtimeIdentifier,
            sessionID: sessionID,
        )
    }
}
