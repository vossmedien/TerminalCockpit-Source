import ClaudeCLIAdapter
import CoreDomain
import Foundation
import Synchronization

/// Claude Code never starts a lost stdio MCP server again by itself, and the Cockpit's own helper can end
/// with an app restart (18.11.2026: seven Claude tiles in a day, bb0f14be at 08:43:35 right after the
/// restart at 08:43:18). Relaunching the idle Claude tile with `--resume` spawns a fresh stdio MCP server
/// without typing `/mcp reconnect` into the composer (TC#268 P8, measured on Claude Code 2.1.337). Only
/// when relaunch fails for a technical reason (never across STOP/reserve) does the marked fallback type
/// `/mcp reconnect terminal_cockpit` with a visible notice. At most `attempts` per loss, `spacing` apart;
/// an unmended loss stays for the hourly watchdog (`CockpitStallGuard`, `toolsDisconnected`).
/// A working tile waits for its next idle moment (`Hold`): after install 2089 (11.12.2026) 13 working tiles got
/// no attempt at all, yet reached the user's inbox as "Neuverbindung ohne Wirkung" (TC#357).
enum CockpitToolsReconnect {
    static let command = "/mcp reconnect \(ClaudeCockpitTools.serverName)"
    static let attempts = 3
    static let spacing: TimeInterval = 120
    static let interval: TimeInterval = 30

    struct Attempt: Equatable {
        let lost: Date
        var count: Int
        var last: Date
    }

    @MainActor static var tried: [SessionID: (conversation: UUID, attempt: Attempt)] = [:]
    @MainActor static var inFlight = Set<SessionID>()
    @MainActor static var lastRun = Date.distantPast
    /// Losses already mended by relaunching the Claude process: Claude Code 2.1.337 starts a fresh MCP
    /// server on `--resume` without appending an `addedNames` delta to the old transcript.
    private static let mendedLosses = Mutex(Set<Date>())

    /// The attempt to record now, or nil: a new loss starts counting again.
    static func next(lost: Date, previous: Attempt?, now: Date) -> Attempt? {
        guard let previous, previous.lost == lost else { return .init(lost: lost, count: 1, last: now) }
        guard previous.count < attempts, now.timeIntervalSince(previous.last) >= spacing else { return nil }
        return .init(lost: lost, count: previous.count + 1, last: now)
    }

    static func recordMended(_ lost: Date) {
        mendedLosses.withLock { _ = $0.insert(lost) }
        heldLosses.withLock { $0[lost] = nil }
    }

    /// True when this loss was already mended by a relaunch or predates the currently running Claude
    /// process (whose startup launched a fresh `--mcp-config` server).
    static func isMended(_ lost: Date, processStartedAt: Date?) -> Bool {
        if mendedLosses.withLock({ $0.contains(lost) }) {
            return true
        }
        return processStartedAt.map { $0 > lost } ?? false
    }

    static func resetMendedForTesting() {
        mendedLosses.withLock { $0.removeAll() }
        heldLosses.withLock { $0.removeAll() }
    }
}

extension CockpitToolsReconnect {
    /// What a relaunch would end, so the reconnect waits for the tile's next idle moment (TC#357).
    enum Hold: String, Equatable, Sendable {
        case working = "turn running"
        case backgroundTasks = "background tasks running"
        case subagents = "subagents running"
    }

    /// The last hold seen for one loss, and the last moment it may still have held (seen held, or first seen gone).
    struct HoldNote: Equatable, Sendable {
        var hold: Hold?
        var heldUntil: Date
    }

    /// A tile held this long without one idle moment is reported after all: the relaunch never found its turn.
    static let heldLimit: TimeInterval = 2 * 3600
    fileprivate static let heldLosses = Mutex([Date: HoldNote]())

    static func hold(working: Bool, backgroundTasks: Int, subagents: Int) -> Hold? {
        [(working, Hold.working), (backgroundTasks > 0, .backgroundTasks), (subagents > 0, .subagents)]
            .first { $0.0 }?.1
    }

    /// The hold a transcript shows for a Claude process started at `processStart`; `working` adds the
    /// activity monitor's view.
    static func hold(of transcript: ClaudeTranscript, processStart: Date, working: Bool = false) -> Hold? {
        hold(
            working: working || transcript.isWorking,
            backgroundTasks: transcript.runningBackgroundTasks(since: processStart),
            subagents: transcript.runningSubagents(since: processStart),
        )
    }

    /// Records what holds the reconnect of a loss back, or that nothing does any more; logs each new hold once,
    /// so the log says why a tile was not relaunched. Losses older than twice `heldLimit` are forgotten.
    static func noteHold(_ hold: Hold?, lost: Date, session: SessionID, now: Date = Date()) {
        let fresh = heldLosses.withLock { held -> Bool in
            let previous = held[lost]
            if hold != nil || previous?.hold != nil {
                held[lost] = HoldNote(hold: hold, heldUntil: now)
            }
            held = held.filter { now.timeIntervalSince($0.key) < 2 * heldLimit }
            return hold != nil && previous?.hold != hold
        }
        guard fresh, let hold else { return }
        let id = session.rawValue.uuidString
        CockpitOrchestrationLog.logger.notice(
            "cockpit tools reconnect waits for idle in \(id, privacy: .public): \(hold.rawValue, privacy: .public)",
        )
    }
}

extension CockpitRootView {
    /// Every idle running Claude tile whose transcript names the Cockpit's MCP server lost gets a fresh
    /// MCP server via `--resume` relaunch (no slash typed); only a technical relaunch failure falls back
    /// to marked typing with a notice.
    func reconnectCockpitTools(now: Date = Date()) async {
        guard now.timeIntervalSince(CockpitToolsReconnect.lastRun) >= CockpitToolsReconnect.interval else { return }
        CockpitToolsReconnect.lastRun = now
        for session in workspaceSessions where session.isClaudeSession {
            await reconnectCockpitTools(in: session, now: now)
        }
    }

    private func reconnectCockpitTools(in session: WorkspaceSession, now: Date) async {
        guard let conversation = session.threadID.flatMap(UUID.init(uuidString:)),
              let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
              !CockpitToolsReconnect.inFlight.contains(session.id),
              !ClaudeActivityMonitor.shared.working.contains(session.id),
              claudeMayType(session.id),
              !scopeStopped(session), !questionCenter.isDelivering(to: session.id)
        else { return }
        let directory = URL(fileURLWithPath: session.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        // The same tail as the loop check, so both share one cached read.
        guard let transcript = await Task.detached(priority: .utility, operation: {
            ClaudeTranscript.readCheckingCockpitTools(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
                tailBytes: 400_000,
            )
        }).value else { return }
        guard let lost = transcript.cockpitToolsDisconnectedAt else {
            CockpitToolsReconnect.tried[session.id] = nil
            return
        }
        let processStart = runtime.lifecycle.processIdentifier
            .flatMap { CockpitProcessAncestryStarts.startDate(of: $0) }
        if CockpitToolsReconnect.isMended(lost, processStartedAt: processStart) {
            // A later process started a fresh server: the hourly watchdog must not report the loss either.
            CockpitToolsReconnect.recordMended(lost)
            CockpitToolsReconnect.tried[session.id] = nil
            return
        }
        // A relaunch ends this process's turn, open background shells and subagents: the tile waits for them.
        let hold = CockpitToolsReconnect.hold(of: transcript, processStart: processStart ?? .distantPast)
        CockpitToolsReconnect.noteHold(hold, lost: lost, session: session.id, now: now)
        guard hold == nil, !CockpitToolsReconnect.justPaused(session.id, now: now),
              claudeMayType(session.id),
              let permit = CockpitGlobalStopPolicy.shared.workPermit(),
              CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil
        else { return }
        let previous = CockpitToolsReconnect.tried[session.id]
        guard let attempt = CockpitToolsReconnect.next(
            lost: lost, previous: previous?.conversation == conversation ? previous?.attempt : nil, now: now,
        ) else { return }
        CockpitToolsReconnect.tried[session.id] = (conversation, attempt)
        await performToolsReconnect(session, lost: lost, attempt: attempt, permit: permit)
    }

    private func performToolsReconnect(
        _ session: WorkspaceSession, lost: Date, attempt: CockpitToolsReconnect.Attempt,
        permit: CockpitGlobalStopPermit,
    ) async {
        let id = session.id.rawValue.uuidString
        CockpitToolsReconnect.inFlight.insert(session.id)
        defer { CockpitToolsReconnect.inFlight.remove(session.id) }
        do {
            try await relaunchClaude(session, model: session.model, effort: session.reasoning)
            CockpitToolsReconnect.recordMended(lost)
            WatchdogSlashFallback.clearFeedback(kind: .toolsReconnect, sessionID: session.id)
            CockpitOrchestrationLog.logger.notice(
                "cockpit tools reconnect \(attempt.count) via relaunch (no slash): \(id, privacy: .public)",
            )
        } catch {
            await recoverOriginalClaudeAfterSwitch(session, permit: permit)
            guard WatchdogSlashFallback.allowsTypedFallback(
                error: error, permitCurrent: CockpitGlobalStopPolicy.shared.isCurrent(permit),
                scopeStopped: scopeStopped(session),
                reserveBlocked: CockpitAccountWorkReserve.shared.blocked[session.accountID] != nil,
            ) else {
                CockpitOrchestrationLog.logger.notice(
                    "cockpit tools reconnect held in \(id, privacy: .public): \(error, privacy: .public)",
                )
                return
            }
            guard claudeMayType(session.id), !claudeTypingIsBusy(session.id) else { return }
            let stamp = Int(lost.timeIntervalSince1970)
            if let entry = WatchdogSlashFallback.record(
                kind: .toolsReconnect, sessionID: session.id, typedFallback: true,
                reason: "Relaunch zum MCP-Neustart fehlgeschlagen (\(error.localizedDescription))",
                dedupKey: "tools-reconnect|\(id)|\(stamp)",
            ) {
                CockpitAccountWorkReserve.shared.inputFeedback[session.id] = entry.noticeText
            }
            typeIntoClaudeInOwnSlot(CockpitToolsReconnect.command, sessionID: session.id)
        }
    }
}

extension CockpitToolsReconnect {
    /// The loss the reconnects had time to mend and did not: for the watchdog. Older than all attempts
    /// with their spacing, also after a restart that forgot them.
    /// A goal the Cockpit paused moments ago: its Escape and `/goal clear` go first.
    @MainActor static func justPaused(_ id: SessionID, now: Date) -> Bool {
        CockpitClaudeGoalWaits.wait(for: id).map { now.timeIntervalSince($0.since) < interval } ?? false
    }

    /// A loss held by running work is no failed reconnect: it waits for the tile's idle moment, at most
    /// `heldLimit`; once the hold ends, the attempts get their full window again from then on.
    static func unmended(_ lost: Date?, now: Date = Date()) -> Date? {
        let window = spacing * Double(attempts + 1)
        guard let lost, !mendedLosses.withLock({ $0.contains(lost) }), now.timeIntervalSince(lost) >= window
        else { return nil }
        // Held: wait up to `heldLimit` from the loss; released: the attempts' window from the release.
        if let note = heldLosses.withLock({ $0[lost] }),
           note.hold != nil ? now.timeIntervalSince(lost) < heldLimit : now.timeIntervalSince(note.heldUntil) < window {
            return nil
        }
        return lost
    }
}

/// Explicit receipt and one-time notice for P8 watchdog slash/menu fallbacks (TC#268 P8).
@MainActor
enum WatchdogSlashFallback {
    enum Kind: String, Equatable, Sendable {
        case toolsReconnect = "tools-reconnect"
        case goalClear = "goal-clear"
        case ultracode
        case limitMenuContinuation = "limit-menu"

        var label: String {
            switch self {
            case .toolsReconnect: "/mcp reconnect"
            case .goalClear: "/goal clear"
            case .ultracode: "/effort ultracode"
            case .limitMenuContinuation: "Limitmenü-Fortsetzung"
            }
        }
    }

    struct Entry: Equatable, Sendable {
        let kind: Kind
        let sessionID: SessionID
        let typedFallback: Bool
        let reason: String
        let at: Date

        var noticeText: String {
            let mode = typedFallback ? "getippt (Fallback)" : "nicht ausgeführt (kein Tastendruck)"
            return "[Cockpit] \(kind.label) – \(mode): \(reason)"
        }
    }

    static var recorded: [String: Entry] = [:]
    private static var toldKeys = Set<String>()

    @discardableResult
    static func record(
        kind: Kind, sessionID: SessionID, typedFallback: Bool, reason: String,
        dedupKey: String? = nil, now: Date = Date(),
    ) -> Entry? {
        let id = sessionID.rawValue.uuidString
        let entry = Entry(kind: kind, sessionID: sessionID, typedFallback: typedFallback, reason: reason, at: now)
        recorded["\(kind.rawValue)|\(id)"] = entry
        guard toldKeys.insert(dedupKey ?? "\(kind.rawValue)|\(id)|\(reason)").inserted else { return nil }
        CockpitOrchestrationLog.logger.notice("\(entry.noticeText, privacy: .public)")
        return entry
    }

    static func clearFeedback(kind: Kind, sessionID: SessionID) {
        guard let previous = recorded.removeValue(forKey: "\(kind.rawValue)|\(sessionID.rawValue.uuidString)"),
              CockpitAccountWorkReserve.shared.inputFeedback[sessionID] == previous.noticeText else { return }
        CockpitAccountWorkReserve.shared.inputFeedback[sessionID] = nil
    }

    /// Never falls back across STOP, scope stop, account reserve or cancellation.
    nonisolated static func allowsTypedFallback(
        error: Error, permitCurrent: Bool, scopeStopped: Bool, reserveBlocked: Bool,
    ) -> Bool {
        permitCurrent && !scopeStopped && !reserveBlocked && !(error is CancellationError)
    }

    static func resetForTesting() {
        recorded.removeAll()
        toldKeys.removeAll()
    }
}
