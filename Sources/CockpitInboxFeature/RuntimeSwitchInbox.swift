import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// A provider/model switch asked for from outside the app, for example by an agent through the
/// helper's `runtime-switch` command. It waits in the inbox while the app is not running and goes
/// through the same switch path as the "Sessions zentral steuern" sheet once the app takes it.
/// Permissions are deliberately not part of it: they change only on a direct user action in the app.
public struct RuntimeSwitchRequest: Codable, Equatable, Sendable, Identifiable {
    public static let allSessions = "alle"
    public static let coordinator = "orchestrator"
    public static let projectLeads = "leads"

    /// A request names either one tile (full or short ID) or one of the collective scopes.
    public static func isScopeWord(_ session: String) -> Bool {
        [allSessions, coordinator, projectLeads].contains(session.lowercased())
    }

    public let id: String
    /// One tile (full ID or a prefix of it, as `cockpit_sessions` shows the short form), `alle` (every
    /// open or running session plus the coordinator), `leads` (every open or running project lead) or
    /// `orchestrator`.
    public let session: String
    public let provider: String?
    public let account: String?
    public let model: String?
    public let reasoning: String?
    /// Coordinator-only service-tier change. Nil keeps the existing Fast choice.
    public let fastMode: Bool?
    /// Coordinator only: true pauses it like the user's pause button (kept across restarts), false
    /// resumes it like "Fortsetzen" (TC#156). Nil leaves the pause as it is.
    public let pausesCoordinator: Bool?
    /// One exact tile only: release its own manual stop latch before the switch, so a stopped tile's
    /// open work can move to another provider. A project stop is never released here.
    public let releaseSessionLatch: Bool?
    /// `alle` only: ends every running batch instead of switching (TC#152). Tiles not yet begun are
    /// skipped; a tile already switching finishes on its own path.
    public let cancel: Bool?
    public let createdAt: Date
    /// The managed tile that asked to switch another tile; the app requires the target to be its own
    /// linked worker. Nil for the tile itself and the operator path.
    public var caller: String?
    /// Where the request came from (`ControlOrigin`), always named; old files without it: `.legacy`, ORIGIN_MISSING.
    public let origin: ControlOrigin

    public init(
        id: String = UUID().uuidString.lowercased(), session: String, provider: String?, account: String?,
        model: String?, reasoning: String?, fastMode: Bool? = nil, releaseSessionLatch: Bool? = nil,
        cancel: Bool? = nil, pausesCoordinator: Bool? = nil, createdAt: Date = Date(), caller: String? = nil,
        origin: ControlOrigin,
    ) {
        self.pausesCoordinator = pausesCoordinator
        self.cancel = cancel
        self.caller = caller
        self.origin = origin
        self.releaseSessionLatch = releaseSessionLatch
        self.id = id
        self.session = session
        self.provider = provider
        self.account = account
        self.model = model
        self.reasoning = reasoning
        self.fastMode = fastMode
        self.createdAt = createdAt
    }
}

/// What the app did with a request; one line per session (and the coordinator) it touched.
public struct RuntimeSwitchResult: Codable, Equatable, Sendable {
    public let requestID: String
    public let applied: Int
    public let total: Int
    public let lines: [String]
    public let finishedAt: Date
    /// Missing on legacy completed results. Unknown claims never authorize another effect.
    public let phase: RuntimeSwitchResultPhase?
    /// Why nothing reached the session when `phase` is `blocked`, e.g. `draft_in_input`.
    public let reason: String?
    /// The app process that claimed a `running` request; a claim whose process ended reads `unknown`.
    public let claimant: RuntimeControlClaimant?
    /// The selection that held the input, so a caller can answer it with `cockpit_session_answer`.
    public let dialog: SessionDialogSummary?

    public init(
        requestID: String, applied: Int, total: Int, lines: [String], finishedAt: Date = Date(),
        phase: RuntimeSwitchResultPhase? = nil, reason: String? = nil, dialog: SessionDialogSummary? = nil,
        claimant: RuntimeControlClaimant? = nil,
    ) {
        self.requestID = requestID
        self.applied = applied
        self.total = total
        self.lines = lines
        self.finishedAt = finishedAt
        self.phase = phase
        self.reason = reason
        self.dialog = dialog
        self.claimant = claimant
    }
}

public enum RuntimeSwitchResultPhase: String, Codable, Sendable {
    /// The input was held by the tile (draft, typing, open dialog); nothing was entered.
    case blocked
    case unknown
    /// Claimed by the running app and still in progress. Before 19.10.2026 the claim already read
    /// `unknown`, so a caller polling during a coordinator switch saw "unknown" for an applied switch.
    case running
}

/// The claiming app process by PID and start time; a reused PID is another process.
public struct RuntimeControlClaimant: Codable, Equatable, Sendable {
    public let pid: Int32
    public let seconds: UInt64
    public let microseconds: UInt64

    public init(pid: Int32, seconds: UInt64, microseconds: UInt64) {
        self.pid = pid
        self.seconds = seconds
        self.microseconds = microseconds
    }

    public static func current() -> Self? {
        capture(getpid())
    }

    static func capture(_ pid: Int32) -> Self? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return .init(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }

    /// The claiming process still runs; anything unreadable counts as ended.
    public var isAlive: Bool {
        Self.capture(pid) == self
    }
}

/// An open selection in a tile: its question and numbered options, as the Cockpit reads them.
public struct SessionDialogSummary: Codable, Equatable, Sendable {
    public let prompt: String?
    public let options: [String]
    /// The question instance, page and tile binding; `cockpit_session_answer` names it as `dialog`.
    /// Nil when the Cockpit only reads a selection on screen that it cannot answer.
    public let id: String?

    public init(prompt: String?, options: [String], id: String? = nil) {
        self.prompt = prompt
        self.options = options
        self.id = id
    }
}

public extension DelegationInbox {
    func submit(_ request: RuntimeSwitchRequest) throws {
        try submitRuntimeControl(request, id: request.id, prefix: "runtime-switch-request-")
    }

    /// Read-only candidates; the consumer claims the original request immediately before effect.
    func pendingRuntimeSwitchRequests() -> [RuntimeSwitchRequest] {
        pendingRuntimeControls(prefix: "runtime-switch-request-").sorted { $0.createdAt < $1.createdAt }
    }

    func claimRuntimeSwitchRequest(_ request: RuntimeSwitchRequest) throws -> Bool {
        try claimRuntimeControl(request, id: request.id, prefix: "runtime-switch-request-")
    }

    func record(_ result: RuntimeSwitchResult) throws {
        try recordRuntimeControl(result)
    }

    /// Nil while queued; an unknown claim is durable even after an interrupted app process.
    func runtimeSwitchResult(for requestID: String) -> RuntimeSwitchResult? {
        runtimeControlResult(requestID)
    }

    /// Whether the request still waits for the app.
    func isWaiting(_ requestID: String) -> Bool {
        runtimeControlWaiting(requestID, prefix: "runtime-switch-request-")
    }
}

/// A goal for one tile, asked for by code (helper `session-goal`); the app sets it through the same
/// path as a goal typed in the tile: stored for the tile, `/goal` for Claude, a native goal for Codex.
public struct SessionGoalRequest: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let session: String
    /// The goal to set, or for `clear` the reason the goal ends.
    public let goal: String
    public let createdAt: Date
    /// Ends the tile's native goal instead of setting one (Claude `/goal clear`, Codex complete).
    public var clear: Bool?
    /// The managed tile that asked to end another tile's goal; the app requires it to be the
    /// target's lead (its worker link's parent). Nil for the tile itself and the operator path.
    public var caller: String?
    /// Explicit permission to discard a draft left in the tile's input line before the goal goes
    /// in. Never implied: without it a draft holds the goal and the receipt says so.
    public var discardDraft: Bool?
    /// Where the request came from (`ControlOrigin`), always named; old files without it: `.legacy`, ORIGIN_MISSING.
    public let origin: ControlOrigin

    public init(
        id: String = UUID().uuidString.lowercased(), session: String, goal: String, createdAt: Date = Date(),
        clear: Bool? = nil, caller: String? = nil, discardDraft: Bool? = nil, origin: ControlOrigin,
    ) {
        self.origin = origin
        self.id = id
        self.session = session
        self.goal = goal
        self.createdAt = createdAt
        self.clear = clear
        self.caller = caller
        self.discardDraft = discardDraft
    }
}

public extension DelegationInbox {
    func submit(_ request: SessionGoalRequest) throws {
        try submitRuntimeControl(request, id: request.id, prefix: "session-goal-request-")
    }

    func pendingSessionGoalRequests() -> [SessionGoalRequest] {
        pendingRuntimeControls(prefix: "session-goal-request-").sorted { $0.createdAt < $1.createdAt }
    }

    func claimSessionGoalRequest(_ request: SessionGoalRequest) throws -> Bool {
        try claimRuntimeControl(request, id: request.id, prefix: "session-goal-request-")
    }

    func isGoalWaiting(_ requestID: String) -> Bool {
        runtimeControlWaiting(requestID, prefix: "session-goal-request-")
    }
}
