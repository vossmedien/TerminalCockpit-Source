import Foundation

/// Row shapes of `protocol/src/index.ts`. Optionals are omitted from JSON when nil.
public struct LeitstandOrchestrator: Encodable, Sendable, Equatable {
    public var enabled: Bool
    public var paused: Bool
    public var mode: String
    public var supervised: Int?

    public init(enabled: Bool, paused: Bool, mode: String) {
        self.enabled = enabled
        self.paused = paused
        self.mode = mode
    }
}

/// Area `status`: one row with id "mac".
public struct LeitstandStatusRow: LeitstandRow {
    public struct Actions: Encodable, Sendable, Equatable {
        public var enabled: Bool
        public var reason: String?

        public init(enabled: Bool, reason: String? = nil) {
            self.enabled = enabled
            self.reason = reason
        }
    }

    public struct Counts: Encodable, Sendable, Equatable {
        public var waiting: Int
        public var working: Int
        public var ready: Int
        public var toCheck: Int
        public var doneToday: Int
        /// Optional (TC#179): every open entry of `cockpit_inbox_decisions` that rings now, board tickets
        /// included; the questions area plus `notices` carry the same entries.
        public var open: Int?
        /// Optional (TC#421): hung workers now, tickets released from „In Arbeit“ in the last hour (hourly report).
        public var hungWorkers, inWorkReleased: Int?

        public init(waiting: Int, working: Int, ready: Int, toCheck: Int, doneToday: Int) {
            self.waiting = waiting
            self.working = working
            self.ready = ready
            self.toCheck = toCheck
            self.doneToday = doneToday
        }
    }

    public let id = "mac"
    public var launchHeld: Bool
    public var orchestrator: LeitstandOrchestrator?
    public var actions: Actions
    public var counts: Counts
    /// Optional (TC#179): the open inbox entries no question row carries (stalls, failed or waiting
    /// results); a web client that does not know the field still shows everything else unchanged.
    public var notices: [LeitstandNotice]?

    public init(launchHeld: Bool, actions: Actions, counts: Counts) {
        self.launchHeld = launchHeld
        self.actions = actions
        self.counts = counts
    }
}

/// An open inbox entry that is no question row (TC#179), keyed like `cockpit_inbox_decisions`.
public struct LeitstandNotice: Encodable, Sendable, Equatable {
    public var eventID: String
    /// `recovery`, `result`, `decision` … as the inbox names it.
    public var kind: String
    public var status: String
    public var title: String
    public var text: String
    public var project: String?
    public var sessionID: String?
    public var updatedAt: Date
    public var shortID: String? // TC#226 / TC#236: Q<n> bound to eventID

    public init(
        eventID: String, kind: String, status: String, title: String, text: String, updatedAt: Date,
    ) {
        self.eventID = eventID
        self.kind = kind
        self.status = status
        self.title = title
        self.text = text
        self.updatedAt = updatedAt
    }
}

public enum LeitstandSessionState: String, Encodable, Sendable {
    case question, approval, check, stalled, limited, working
    case background, ready, done, paused, stopped, sleeping, disconnected
}

public enum LeitstandSessionRole: String, Encodable, Sendable {
    case orchestrator, lead, worker, chat, session
}

/// Area `sessions`: one row per open session; id is the session id.
public struct LeitstandSessionRow: LeitstandRow {
    public struct ChecklistItem: Encodable, Sendable, Equatable {
        public var title: String
        public var done: Bool
        public init(title: String, done: Bool) {
            self.title = title
            self.done = done
        }
    }

    public enum ParentState: String, Encodable, Sendable {
        case open, running, reported, adopted
    }

    public struct Parent: Encodable, Sendable, Equatable {
        public var sessionID: String
        public var delegationID: String
        public var state: ParentState
        public init(sessionID: String, delegationID: String, state: ParentState) {
            self.sessionID = sessionID
            self.delegationID = delegationID
            self.state = state
        }
    }

    public let id: String
    public var projectID: String
    public var project: String
    public var title: String
    public var role: LeitstandSessionRole
    public var provider: String
    public var model: String
    public var state: LeitstandSessionState
    public var reasoning: String?
    public var account: String?
    public var stateSince: Date?
    public var stateLine: String?
    public var goal: String?
    /// 0...1 when the session reports progress.
    public var goalProgress: Double?
    public var startedAt: Date?
    public var branch: String?
    /// "owner/repo#12".
    public var issue: String?
    public var blocker: String?
    public var blockerOwner: String?
    public var lastMessage: String?
    public var checklist: [ChecklistItem]?
    public var subagents: Int?
    public var backgroundTasks: Int?
    public var tokensUsed: Int?
    /// 0...1 of the account's window.
    public var quotaRemaining: Double?
    public var supervised: Bool?
    public var processRunning: Bool?
    public var parent: Parent?
    public var waveMode: String?
    public var waveTickets: [String]?
    public var ownedFilesCount: Int?
    public var agentMode: String?
    public init(
        id: String, projectID: String, project: String, title: String,
        role: LeitstandSessionRole, provider: String, model: String, state: LeitstandSessionState,
    ) {
        self.id = id
        self.projectID = projectID
        self.project = project
        self.title = title
        self.role = role
        self.provider = provider
        self.model = model
        self.state = state
    }
}

/// Area `graph`: one row with id "graph".
public struct LeitstandGraphRow: LeitstandRow {
    public struct Router: Encodable, Sendable, Equatable {
        public var mode: String
        public var available: Bool

        public init(mode: String, available: Bool) {
            self.mode = mode
            self.available = available
        }
    }

    public struct Overlap: Encodable, Sendable, Equatable {
        public var sessionIDs: [String]
        public var files: Int
        public var sharesCheckout: Bool

        public init(sessionIDs: [String], files: Int, sharesCheckout: Bool) {
            self.sessionIDs = sessionIDs
            self.files = files
            self.sharesCheckout = sharesCheckout
        }
    }

    public struct QuietProject: Encodable, Sendable, Equatable {
        public var projectID: String
        public var project: String

        public init(projectID: String, project: String) {
            self.projectID = projectID
            self.project = project
        }
    }

    public let id = "graph"
    public var orchestrator: LeitstandOrchestrator?
    public var router: Router?
    public var overlaps: [Overlap]
    public var quietProjects: [QuietProject]

    public init(overlaps: [Overlap], quietProjects: [QuietProject]) {
        self.overlaps = overlaps
        self.quietProjects = quietProjects
    }
}

public enum LeitstandEventRowKind: String, Encodable, Sendable {
    case assessment, followup, answer, userReply, completion, quotaPause
    case subagentRequest, cockpitNote, delegationRequested, delegationStarted
    case delegationReported, overlap, reply, report
}

/// Area `events`: the live stream, newest first, at most 100.
public struct LeitstandEventRow: LeitstandRow {
    public let id: String
    public var at: Date
    public var kind: LeitstandEventRowKind
    public var sessionID: String?
    public var peerSessionID: String?
    public var project: String?
    public var text: String?
    public var forUser: Bool?

    public init(id: String, at: Date, kind: LeitstandEventRowKind) {
        self.id = id; self.at = at; self.kind = kind
    }
}

public enum LeitstandQuestionKind: String, Encodable, Sendable {
    case question, decision, approval, boardDecision, pleaseCheck
}

/// Area `questions`: everything that waits for the user; id is the question id.
public struct LeitstandQuestionRow: LeitstandRow {
    public struct Choice: Encodable, Sendable, Equatable {
        public var number: Int
        public var label: String

        public init(number: Int, label: String) {
            self.number = number
            self.label = label
        }
    }

    public struct Issue: Encodable, Sendable, Equatable {
        public var repository: String
        public var number: Int
        public var title: String

        public init(repository: String, number: Int, title: String) {
            self.repository = repository
            self.number = number
            self.title = title
        }
    }

    public let id: String
    public var sessionID: String?
    public var project: String
    public var kind: LeitstandQuestionKind
    public var text: String
    public var askedAt: Date
    public var timeSensitive: Bool?
    public var choices: [Choice]?
    public var choicePrompt: String?
    /// Page key of a multi-page dialog; sent back with `question.choose`.
    public var page: String?
    public var allowsFreeText: Bool
    public var macOnly: Bool?
    public var issue: Issue?
    public var eventID: String? // TC#179: entry of cockpit_inbox_decisions
    public var shortID: String? // TC#226 / TC#236: Q<n> bound to eventID

    public init(
        id: String, project: String, kind: LeitstandQuestionKind, text: String,
        askedAt: Date, allowsFreeText: Bool,
    ) {
        self.id = id
        self.project = project
        self.kind = kind
        self.text = text
        self.askedAt = askedAt
        self.allowsFreeText = allowsFreeText
    }
}
