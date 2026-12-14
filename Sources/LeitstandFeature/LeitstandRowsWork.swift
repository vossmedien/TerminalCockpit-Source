import Foundation

public enum LeitstandBoardColumn: String, Encodable, Sendable {
    case eingang = "Eingang"
    case zugeordnet = "Zugeordnet"
    case briefing = "Briefing"
    case bereit = "Bereit"
    case inArbeit = "In Arbeit"
    case abnahme = "Abnahme"
    case wartetAufDich = "Wartet auf dich"
    case bitteBpruefen = "Bitte prüfen"
    case erledigt = "Erledigt"
}

/// Area `board`: one row per issue, id "owner/repo#12".
public struct LeitstandBoardRow: LeitstandRow {
    public struct Evidence: Encodable, Sendable, Equatable {
        public var key: String
        public var label: String
        public var done: Bool
        public var detail: String?

        public init(key: String, label: String, done: Bool, detail: String? = nil) {
            self.key = key
            self.label = label
            self.done = done
            self.detail = detail
        }
    }

    public let id: String
    public var project: String
    public var repository: String
    public var number: Int
    public var title: String
    public var column: LeitstandBoardColumn
    public var labels: [String]
    public var changedAt: Date?
    public var complexity: String?
    public var reviewRound: Int
    public var sessionID: String?
    /// Only in "Bitte prüfen": names the delivery the user judges; `board.verdict` sends it back.
    public var occurrence: String?
    /// The evidence chain in order; `done` false marks the next missing proof.
    public var evidence: [Evidence]
    public var nextStep: String?
    /// Optional (TC#179): only in "Bereit", why the ticket does not move on its own (WIP limit, STOP, a
    /// lead's reservation, or no one who starts it); `nextStep` names the same.
    public var startHold: String?
    /// Exact board stage when `column` maps a newer stage (`"umgesetzt"`) to its compatible column.
    public var stage: String?

    public init(
        project: String, repository: String, number: Int, title: String,
        column: LeitstandBoardColumn, labels: [String], reviewRound: Int, evidence: [Evidence],
    ) {
        id = "\(repository)#\(number)"
        self.project = project
        self.repository = repository
        self.number = number
        self.title = title
        self.column = column
        self.labels = labels
        self.reviewRound = reviewRound
        self.evidence = evidence
    }
}

/// Second row of the `board` area, id "board".
public struct LeitstandBoardStateRow: LeitstandRow {
    public enum Problem: String, Encodable, Sendable {
        case notConnected, readFailed, tokenRejected
        /// GitHub's rate limit is used up (TC#198); `rateLimitResetAt` says when it refills, if known.
        case rateLimited
    }

    public struct WIP: Encodable, Sendable, Equatable {
        public var project: String
        public var inProgress: Int
        public var limit: Int

        public init(project: String, inProgress: Int, limit: Int) {
            self.project = project
            self.inProgress = inProgress
            self.limit = limit
        }
    }

    public let id = "board"
    public var connected: Bool
    public var problem: Problem?
    /// When the Mac last read the board from GitHub.
    public var fetchedAt: Date?
    /// With `problem == .rateLimited`: when GitHub refills the limit, from the answer's `x-ratelimit-reset`.
    public var rateLimitResetAt: Date?
    public var repositories: [String]
    public var wip: [WIP]
    public var intakeWaiting: Int
    /// When the last automatic intake pass started (#32); nil before the first one.
    public var intakeLastRunAt: Date?

    public init(connected: Bool, repositories: [String], wip: [WIP], intakeWaiting: Int) {
        self.connected = connected
        self.repositories = repositories
        self.wip = wip
        self.intakeWaiting = intakeWaiting
    }
}

public enum LeitstandTaskPhase: String, Encodable, Sendable {
    case open, working, waiting, decision, acceptance, accepted, archived
}

/// Area `tasks`: workflow tasks; id is the task id.
public struct LeitstandTaskRow: LeitstandRow {
    public struct Criterion: Encodable, Sendable, Equatable {
        public var id: String
        public var title: String
        /// The word the Mac shows ("offen", "erfüllt", ...).
        public var status: String
        /// What counts.
        public var done: Bool

        public init(id: String, title: String, status: String, done: Bool) {
            self.id = id
            self.title = title
            self.status = status
            self.done = done
        }
    }

    public struct Stage: Encodable, Sendable, Equatable {
        public var id: String
        public var title: String
        public var required: Bool
        /// Evidence for the current contract exists.
        public var done: Bool

        public init(id: String, title: String, required: Bool, done: Bool) {
            self.id = id
            self.title = title
            self.required = required
            self.done = done
        }
    }

    public struct Review: Encodable, Sendable, Equatable {
        public var id: String
        public var revision: Int
        public var title: String
        /// The word the Mac shows for the package's state.
        public var status: String
        /// The result is back and fits the current contract's review: "Prüfung übernehmen" is possible.
        public var ready: Bool

        public init(id: String, revision: Int, title: String, status: String, ready: Bool) {
            self.id = id
            self.revision = revision
            self.title = title
            self.status = status
            self.ready = ready
        }
    }

    public struct Stalled: Encodable, Sendable, Equatable {
        public var since: Date
        public var reason: String

        public init(since: Date, reason: String) {
            self.since = since
            self.reason = reason
        }
    }

    public let id: String
    public var projects: [String]
    public var objective: String
    public var phase: LeitstandTaskPhase
    public var sessionID: String?
    public var criteria: [Criterion]
    public var createdAt: Date?
    public var stalled: Stalled?
    /// The contract revision the dashboard's forms are bound to; a task command echoes it.
    public var contract: String?
    /// Every stage of the quality gate (ADR 0048).
    public var stages: [Stage]?
    /// Only the named acceptance is missing.
    public var acceptable: Bool?
    public var independentReview: Bool?
    /// File name of the contract document the task was read from; it can be read again.
    public var document: String?
    /// Review orders of the task; a returned one can be taken over as evidence.
    public var reviews: [Review]?

    public init(
        id: String, projects: [String], objective: String, phase: LeitstandTaskPhase,
        criteria: [Criterion],
    ) {
        self.id = id
        self.projects = projects
        self.objective = objective
        self.phase = phase
        self.criteria = criteria
    }
}

/// Area `completions`: the "Fertig" archive, newest first.
public struct LeitstandCompletionRow: LeitstandRow {
    public let id: String
    public var project: String
    public var title: String
    public var result: String
    public var acceptance: String?
    public var summary: String?
    public var nextStep: String?
    public var provider: String?
    public var model: String?
    public var sessionID: String?
    public var startedAt: Date?
    public var endedAt: Date?
    public var closedAt: Date?

    public init(id: String, project: String, title: String, result: String) {
        self.id = id
        self.project = project
        self.title = title
        self.result = result
    }
}

public enum LeitstandActivityKind: String, Encodable, Sendable {
    case worker, process, subagent, background
}

/// Area `activity`: workers, processes and subagents of every project.
public struct LeitstandActivityRow: LeitstandRow {
    public let id: String
    public var project: String
    public var sessionID: String
    public var session: String
    public var kind: LeitstandActivityKind
    public var title: String
    public var state: String
    public var since: Date?
    public var detail: String?

    public init(
        id: String, project: String, sessionID: String, session: String,
        kind: LeitstandActivityKind, title: String, state: String,
    ) {
        self.id = id
        self.project = project
        self.sessionID = sessionID
        self.session = session
        self.kind = kind
        self.title = title
        self.state = state
    }
}

/// Area `usage`: one row per account.
public struct LeitstandUsageRow: LeitstandRow {
    public struct Window: Encodable, Sendable, Equatable {
        public var label: String
        /// Remaining share 0...1.
        public var remaining: Double
        public var resetsAt: Date?

        public init(label: String, remaining: Double, resetsAt: Date? = nil) {
            self.label = label
            self.remaining = remaining
            self.resetsAt = resetsAt
        }
    }

    public let id: String
    public var account: String
    public var provider: String
    public var windows: [Window]
    public var inUse: Bool
    public var limited: Bool?

    public init(id: String, account: String, provider: String, windows: [Window], inUse: Bool) {
        self.id = id
        self.account = account
        self.provider = provider
        self.windows = windows
        self.inUse = inUse
    }
}
