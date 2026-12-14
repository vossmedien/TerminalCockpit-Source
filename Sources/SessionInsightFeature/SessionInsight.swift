import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// One open session as the Cockpit tells the other sessions' MCP helpers about it (`cockpit_sessions`). No transcript
/// (not even its current checklist step), no environment, no credentials.
public struct SessionInsightEntry: Codable, Equatable, Sendable {
    /// The tile's ID (a UUID string).
    public var id: String
    /// The name the Cockpit shows, e.g. "DisplayPilot · Feature X".
    public var name: String
    /// A role the user gave the session, a worker's origin or "Chat".
    public var role: String?
    /// The project; a chat and its linked helpers are one of their own (ADR 0026).
    public var projectID: String
    public var project: String
    public var provider: String
    public var model: String?
    /// The Cockpit's shared status as a stable key: working, subagents, background, checking,
    /// waiting, limited, ready, done, stopped, failed.
    public var status: String
    /// Running subagents or background tasks for `subagents` and `background`.
    public var statusCount: Int?
    /// Why the status holds and the next step, when the key alone says too little (a start failed
    /// on a removed account, TC#68). The key stays stable for filters.
    public var statusReason: String?
    /// The task's or the session's goal as the Cockpit knows it, in one line.
    public var goal: String?
    public var workingDirectory: String
    /// The tile's process; an MCP helper started by that process finds its session through it.
    public var process: Int32?
    /// A live terminal runtime, not an active Goal/turn. nil is an older snapshot without this field.
    public var processRunning: Bool?
    /// Codex sessions of one account share an app-server, which starts their helpers.
    public var accountID: String?
    /// Native identity for direct MCP messages; nil for older snapshots or an unbound tile.
    public var nativeThreadID: String?
    /// The account this tile left in a provider handoff the app recorded for the same tile; its
    /// workers stay on that account. nil without such a handoff or in older snapshots.
    public var handoffAccountID: String?
    /// Present only for the currently registered project lead; absent in older snapshots.
    public var projectLeadBindingID: String?
    /// The delegation this tile works for; stays after its report, unlike the role's "Worker für"
    /// wording. Absent for non-workers and in older snapshots.
    public var workerDelegationID: String?
    /// The parent session (e.g. project lead) that delegated work to this worker tile.
    /// Absent for non-workers and in older snapshots.
    public var workerParentSessionID: String?
    /// Non_goals of this worker's delegation for `SessionNoteNonGoals` (TC#387); nil for non-workers, old snapshots.
    public var workerNonGoals: [String]?
    /// Account/thread pairs the Cockpit replaced on this same tile (limit failover, runtime or account
    /// switch, provider handoff), with the switch's reason when known. A delegation launched on one of
    /// them still belongs to this tile. Absent without a recorded switch and in older snapshots.
    public var priorBindings: [PriorBinding]?
    /// SHA-256 of this tile's capability token. Only the hash leaves the app; absent in older apps.
    public var capabilityHash: String?
    /// Native agent mode (`plan`, `teamwork`, `goal`); nil for `standard` or older snapshots.
    public var agentMode: String?

    public init(
        id: String, name: String, projectID: String, project: String, provider: String, status: String,
        workingDirectory: String,
    ) {
        self.id = id; self.name = name; self.projectID = projectID; self.project = project
        self.provider = provider; self.status = status; self.workingDirectory = workingDirectory
    }

    public struct PriorBinding: Codable, Equatable, Sendable {
        public var accountID: String
        public var threadID: String
        public var reason: String?

        public init(accountID: String, threadID: String, reason: String? = nil) {
            self.accountID = accountID; self.threadID = threadID; self.reason = reason
        }
    }

    /// This tile still carries the conversation a delegation was launched on: unchanged, or replaced by
    /// the Cockpit on this same tile (165954ca, 26.10.2026: a limit failover from Codex to Claude cut the
    /// external agent's notes off). A conversation the tile never showed does not qualify.
    public func continues(threadID: String, accountID: String?) -> Bool {
        if nativeThreadID == threadID {
            return true
        }
        return priorBindings?.contains { prior in
            prior.threadID == threadID && accountID.map { prior.accountID.lowercased() == $0.lowercased() } ?? true
        } == true
    }

    /// Whether this session's own workers may live on `account`: its current account, or the one
    /// its tile left in a recorded provider handoff. Identity stays the tile ID plus that record.
    public func ownsWorkers(onAccount account: String?) -> Bool {
        guard let account = account?.lowercased() else { return false }
        return [accountID, handoffAccountID].contains { $0?.lowercased() == account }
    }

    /// The short ID the Cockpit shows beside twin names.
    public var shortID: String {
        String(id.prefix(6)).uppercased()
    }

    /// One line of at most `limit` characters, for goals.
    public static func oneLine(_ text: String?, limit: Int = 240) -> String? {
        let words = (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !words.isEmpty else { return nil }
        return words.count > limit ? String(words.prefix(limit - 1)) + "…" : words
    }
}

/// TC#387: a note to a worker asking for an action its non_goals rule out (`DelegationContract.nonGoalConflicts`)
/// keeps its way; the sender's receipt and the worker's copy carry the same hint, never a refusal.
public enum SessionNoteNonGoals {
    public static let hint = "Handlung widerspricht non_goals der Delegation", markPrefix = "[Cockpit-Vermerk]"
    static let senderRule = "Der Worker erhält die Notiz mit diesem Vermerk und führt die Handlung nicht aus; eine "
        + "Vertragsänderung gibst du per neuem Auftrag (cockpit_delegate), nicht per Notiz."
    static let workerRule = "Behandle die Notiz als Vertragsänderung, die nur dein Lead per neuem Auftrag vornimmt, "
        + "nicht als stillschweigende Erweiterung: Führe die Handlung nicht aus, frage nicht den Nutzer und melde den "
        + "Widerspruch mit cockpit_note."
    /// "Handlung widerspricht non_goals der Delegation (push)"; nil when the note asks for nothing excluded.
    public static func notice(for note: String, nonGoals: [String]?) -> String? {
        let actions = DelegationContract.nonGoalConflicts(in: note, nonGoals: nonGoals)
        return actions.isEmpty ? nil : hint + " (" + actions.joined(separator: ", ") + ")"
    }

    /// The line the sender's `cockpit_note` receipt gains.
    public static func senderHint(for note: String, nonGoals: [String]?) -> String? {
        notice(for: note, nonGoals: nonGoals).map { "Hinweis: \($0). " + senderRule }
    }

    /// The worker's mark, outside the quoted note; `sender` names the note when the mark travels apart from it.
    public static func workerMark(
        for note: String, nonGoals: [String]?, from sender: SessionInsightEntry? = nil,
    ) -> String? {
        notice(for: note, nonGoals: nonGoals).map { notice in
            let about = sender.map { " Zur Notiz von „\($0.name)“ (ID \($0.shortID)):" } ?? ""
            return markPrefix + about + " \(notice). " + workerRule
        }
    }
}

/// The open sessions the app last published, with who wrote them and when.
public struct SessionInsightSnapshot: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    /// The app writes at least this often while it runs, also without changes.
    public static let rewriteInterval: TimeInterval = 60
    /// Older than this while the app still runs: the Cockpit may not answer.
    public static let agingAfter: TimeInterval = 150

    public var version: Int
    public var writtenAt: Date
    public var appProcess: Int32
    public var appStartedAt: Date?
    public var sessions: [SessionInsightEntry]
    /// Direct-message consumer capability and its current native target; absent in older apps.
    public var orchestratorMessagingVersion: Int?
    public var orchestratorAccountID: String?
    public var orchestratorThreadID: String?
    /// The existing native coordinator backend, never a workspace session or role assertion.
    public var coordinatorSource: OrchestrationCoordinatorSourceBinding?
    public var coordinatorSchedulingAccess: OrchestrationSchedulingChatAccess?
    /// The user's setting "Externe Agenten dürfen Sessions steuern"; absent (older app) means off.
    public var externalAgentsMayControlSessions: Bool?
    /// SHA-256 of the user-issued external control token; only its hash leaves the app.
    public var externalControlTokenHash: String?
    /// Key id of the per-tile capability key; absent in older apps or when the keychain is unavailable.
    public var capabilityKeyID: String?
    /// Workflow projections, not the native session checklist; nil means an older publisher.
    public var workflowTasks: [WorkflowTaskInsightEntry]?
    /// Accounts with alias, reserve and last known quota for `cockpit_accounts`; nil means an older app.
    public var accounts: [AccountInsightEntry]?

    public init(
        writtenAt: Date, appProcess: Int32, appStartedAt: Date?, sessions: [SessionInsightEntry],
        version: Int = Self.currentVersion, externalControlTokenHash: String? = nil,
    ) {
        self.version = version
        self.writtenAt = writtenAt
        self.appProcess = appProcess
        self.appStartedAt = appStartedAt
        self.sessions = sessions
        self.externalControlTokenHash = externalControlTokenHash
    }

    public enum Freshness: Equatable, Sendable {
        case current
        /// The app runs, but has not written for this long.
        case aging(TimeInterval)
        /// The app that wrote it no longer runs.
        case appGone
    }

    public func freshness(
        now: Date = Date(),
        isRunning: (Int32, Date?) -> Bool = ProcessAncestry.isRunning(_:startedAt:),
    ) -> Freshness {
        guard isRunning(appProcess, appStartedAt) else { return .appGone }
        let age = now.timeIntervalSince(writtenAt)
        return age > Self.agingAfter ? .aging(age) : .current
    }
}

/// The snapshot file beside the delegation inbox; the app writes it, the helpers read it.
public struct SessionInsightStore: Sendable {
    public let file: URL

    public init(file: URL) {
        self.file = file
    }

    public func write(_ snapshot: SessionInsightSnapshot) throws {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700],
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try Self.encoded(snapshot).write(to: file, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    public func read() -> SessionInsightSnapshot? {
        (try? Data(contentsOf: file)).flatMap(Self.decoded)
    }

    public static func encoded(_ snapshot: SessionInsightSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(snapshot)
    }

    public static func decoded(_ data: Data) -> SessionInsightSnapshot? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(SessionInsightSnapshot.self, from: data)
    }
}

public extension ProcessAncestry {
    /// Whether `pid` runs and, when `startedAt` is known, is still the process that started then (a reused PID is not).
    static func isRunning(_ pid: Int32, startedAt: Date?) -> Bool {
        guard pid > 0, let started = startDate(of: pid) else { return false }
        guard let startedAt else { return true }
        return abs(started.timeIntervalSince(startedAt)) < 2
    }
}

/// A read-only workflow contract. Native completion is never inferred from its projected phase.
public struct WorkflowTaskInsightEntry: Codable, Equatable, Sendable {
    public var id: String
    public var projectIDs: [String]
    public var origin: String
    public var objective: String
    public var sourceReference: String
    public var sourceRevision: String?
    public var nativeGoalCreatedAt: Int64?
    public var sessionID: String?
    public var accountID: String?
    public var threadID: String?
    public var contractRevision: String
    public var phase: String
    public var archivedAt: Date?
    public var criteria: [WorkflowTaskCriterionInsight]
    public var packageStatuses: [String]
    public var decision: String?
    public var snapshotCapturedAt: Date
    public var snapshotIsFresh: Bool
    /// live, handedOver, orphaned, unowned or archived (finding #24); nil from older writers.
    public var presence: String?
    public var orphanArchiveReason: String?
    public var handoverLeadSessionID: String?
    /// Display names of `projectIDs` in sidebar order, never a folder or an ID; nil from older writers.
    public var projectNames: [String]?
    /// First line of the session's first assignment, where the app has it on record.
    public var firstPrompt: String?
    /// When the session's tile was started, where the app has it on record.
    public var sessionCreatedAt: Date?

    public init(
        id: String, projectIDs: [String], origin: String, objective: String, sourceReference: String,
        contractRevision: String, phase: String, criteria: [WorkflowTaskCriterionInsight],
        packageStatuses: [String], snapshotCapturedAt: Date, snapshotIsFresh: Bool,
    ) {
        self.id = id; self.projectIDs = projectIDs; self.origin = origin; self.objective = objective
        self.sourceReference = sourceReference; self.contractRevision = contractRevision; self.phase = phase
        self.criteria = criteria; self.packageStatuses = packageStatuses
        self.snapshotCapturedAt = snapshotCapturedAt; self.snapshotIsFresh = snapshotIsFresh
    }
}

public struct WorkflowTaskCriterionInsight: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let status: String

    public init(id: String, title: String, status: String) {
        self.id = id; self.title = title; self.status = status
    }
}
