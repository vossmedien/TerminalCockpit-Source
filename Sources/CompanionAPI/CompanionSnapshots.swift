import Foundation

/// The Mac's liveness signal; the iPhone derives "connected · 4 s ago" or "offline since" from it.
public struct CompanionHeartbeat: CompanionItem {
    public static let kind = CompanionItemKind.heartbeat
    public static let interval: TimeInterval = 60
    /// After this long without a heartbeat the iPhone shows the Mac as offline.
    public static let staleAfter: TimeInterval = 150

    public let macName: String
    public let appBuild: String
    public let accessLevel: CompanionAccessLevel
    public let sentAt: Date
    /// Where the web dashboard and the direct lane live (ADR 0064); nil while the Mac has none.
    public let dashboardURL: String?

    public init(
        macName: String, appBuild: String, accessLevel: CompanionAccessLevel, sentAt: Date, dashboardURL: String? = nil,
    ) {
        self.macName = macName
        self.appBuild = appBuild
        self.accessLevel = accessLevel
        self.sentAt = sentAt
        self.dashboardURL = dashboardURL
    }

    public var itemID: String {
        "mac"
    }

    public func isStale(now: Date = Date()) -> Bool {
        now.timeIntervalSince(sentAt) > Self.staleAfter
    }
}

/// The status every iPhone reads. Its cases are fixed: a new one would make older iPhones drop the
/// whole snapshot. Finer states travel in `CompanionSessionSnapshot.state`.
public enum CompanionSessionStatus: String, Codable, Sendable {
    case working
    /// Nothing runs and nothing is asked: ready, done, not read yet (older iPhones say "wartet").
    case waiting
    case question
    case approval
    /// A failure or a limit.
    case stalled
    case stopped
}

/// The Mac's shared session status, word for word. Travels as a plain string (`state`), so a state
/// an iPhone does not know yet falls back to `status` instead of failing to decode.
public enum CompanionSessionState: String, CaseIterable, Sendable {
    case working
    case subagents
    case background
    case checking
    case unavailable
    case waiting
    case ready
    case done
    case limited
    case stopped
    case failed
    case blocked
    case paused

    /// What an older Mac's status says, for snapshots without `state`.
    public init(legacy status: CompanionSessionStatus) {
        switch status {
        case .working: self = .working
        case .waiting: self = .ready
        case .question, .approval: self = .waiting
        case .stalled: self = .failed
        case .stopped: self = .stopped
        }
    }

    /// The main agent, its subagents or its background work run.
    public var isBusy: Bool {
        self == .working || self == .subagents || self == .background
    }
}

/// Whether the Mac could read the native source that backs a displayed status. The companion must
/// never turn an unavailable App-Server read into an idle, completed or answered state.
/// A session as the iPhone shows it: identity, status and a short read-only feed.
public struct CompanionSessionSnapshot: CompanionItem {
    public static let kind = CompanionItemKind.session
    /// The session's recent replies in full: 5 × 600 characters cut the agents' reports off
    /// mid-sentence on the iPhone (30.09.2026). Still far below CloudKit's 1 MB per record.
    public static let maximumMessages = 12
    public static let maximumMessageLength = 4000

    public struct Message: Codable, Equatable, Sendable {
        public let at: Date
        public let text: String
        /// Native item/segment identity or a retained local identity, absent in older snapshots.
        public let id: String?
        /// True when `at` records first observation, rather than a native creation timestamp.
        public let isObservedTime: Bool?

        public init(at: Date, text: String, id: String? = nil, isObservedTime: Bool? = nil) {
            self.at = at
            self.text = Self.bounded(text)
            self.id = id
            self.isObservedTime = isObservedTime
        }

        /// The first `maximumMessageLength` characters. A text with no more UTF-8 bytes than that has no
        /// more characters either and is kept without a grapheme walk: `prefix` walked every bridged
        /// NSString character by character on each canvas pass (1898 sample). Contiguous UTF-8 once, so
        /// later byte comparisons and hashing do not transcode the same text again.
        static func bounded(_ text: String) -> String {
            var text = text
            text.makeContiguousUTF8()
            guard text.utf8.count > CompanionSessionSnapshot.maximumMessageLength else { return text }
            return String(text.prefix(CompanionSessionSnapshot.maximumMessageLength))
        }

        /// Time and text: a list keyed by this keeps its rows when a newer message arrives.
        public var stableKey: String {
            id ?? "\(at.timeIntervalSince1970)|\(text)"
        }
    }

    public let sessionID: UUID
    public let project: String
    public let title: String
    public let provider: String
    /// The model's name ("Opus 5.5"); effort and modes are in `modelDetail`.
    public let model: String?
    public let account: String?
    public let status: CompanionSessionStatus
    public let statusSince: Date?
    public let goal: String?
    /// Remaining quota as 0...1, when known.
    public let quota: Double?
    public let isPaused: Bool
    /// The session this one works for, when it is a delegated worker.
    public let originSessionID: UUID?
    public let branch: String?
    public var messages: [Message]
    /// The session's own task list; optional, so snapshots from older Macs still decode.
    public var checklist: CompanionChecklist?
    /// A project-independent chat (grouped under "Chats"); optional for older Macs and phones.
    public var isChat: Bool?
    /// The shared status as a `CompanionSessionState` raw value; optional like every field below,
    /// so snapshots from older Macs still decode and older iPhones ignore them.
    public var state: String?
    /// Running subagents and background shells or monitors, when any run.
    public var subagents: Int?
    public var backgroundTasks: Int?
    /// Effort and modes beside the model: "high · Fast · ultracode".
    public var modelDetail: String?
    /// Whether the tile's process runs, from the Mac's runtime; the status alone can say
    /// "waiting" or "failed" for a stopped tile. Optional, so older Macs and apps still decode.
    public var processRunning: Bool?
    /// Native source identity, used to reject commands and results for a tile's former thread.
    public var sourceAccountID: UUID?
    public var sourceThreadID: String?
    /// Mac-published, message-scoped references; absence never grants a client path.
    public var fileLinks: [CompanionFileReference]?
    public var binding: CompanionSessionBinding?
    public var nativeWork: CompanionNativeWorkSnapshot?
    public var modelControl: CompanionModelControlSnapshot?
    /// User-requested summary and the Mac's currently available generation targets.
    public var summary: CompanionSessionSummary?
    public var summaryTargets: [CompanionSummaryTarget]?
    /// The Mac's configured coordinator selection; the phone never guesses it from the source.
    public var summaryDefaultTarget: CompanionSummaryTarget?
    /// The native Goal's actual lifecycle state, when the Mac has an identity-bound read. It is
    /// deliberately separate from the tile state: a running process alone never implies an active Goal.
    public var goalStatus: String?
    /// Whether the native status and recent replies were read completely, bounded or not at all.
    public var observation: CompanionObservation?

    public init(
        sessionID: UUID, project: String, title: String, provider: String, model: String?, account: String?,
        status: CompanionSessionStatus, statusSince: Date?, goal: String?, quota: Double?, isPaused: Bool,
        originSessionID: UUID? = nil, branch: String? = nil, messages: [Message],
    ) {
        self.sessionID = sessionID
        self.project = project
        self.title = title
        self.provider = provider
        self.model = model
        self.account = account
        self.status = status
        self.statusSince = statusSince
        self.goal = goal
        self.quota = quota
        self.isPaused = isPaused
        self.originSessionID = originSessionID
        self.branch = branch
        self.messages = Array(messages.suffix(Self.maximumMessages))
    }

    public var itemID: String {
        sessionID.uuidString
    }

    /// `state` when this iPhone knows it, else what the older `status` says.
    public var displayState: CompanionSessionState {
        state.flatMap(CompanionSessionState.init(rawValue:)) ?? CompanionSessionState(legacy: status)
    }
}

public enum CompanionOrchestrationMode: String, Codable, CaseIterable, Sendable {
    case observe
    case suggest
    case steer
}

/// The coordinator's state plus the canvas edges the phone cannot derive from sessions alone.
public struct CompanionOrchestratorSnapshot: CompanionItem {
    public static let kind = CompanionItemKind.orchestrator

    public struct Delegation: Codable, Equatable, Sendable {
        public let id: String
        public let originSessionID: UUID
        public let workerProvider: String
        public let branch: String?
        public let state: String
        public let needsApproval: Bool

        public init(
            id: String, originSessionID: UUID, workerProvider: String, branch: String?, state: String,
            needsApproval: Bool,
        ) {
            self.id = id
            self.originSessionID = originSessionID
            self.workerProvider = workerProvider
            self.branch = branch
            self.state = state
            self.needsApproval = needsApproval
        }
    }

    public struct Overlap: Codable, Equatable, Sendable {
        public let sessionIDs: [UUID]
        public let fileCount: Int

        public init(sessionIDs: [UUID], fileCount: Int) {
            self.sessionIDs = sessionIDs
            self.fileCount = fileCount
        }
    }

    public let isEnabled: Bool
    public let mode: CompanionOrchestrationMode
    public let isPaused: Bool
    public let supervisedSessionIDs: [UUID]
    public let quota: Double?
    public let tokensToday: Int?
    public var delegations: [Delegation]
    public let overlaps: [Overlap]
    /// A bounded App-Server read may leave the coordinator's current reply unknown. This status
    /// prevents the iPhone from presenting retained chat as a fresh answer.
    public var observation: CompanionObservation?
    /// Explicit Mac-owned project routes; absent on older hosts, never inferred from project labels.
    public var projects: [CompanionProjectCoordinationSnapshot]?
    /// Global host schedules only; nil means unobserved, never an empty or applied reserve state.
    public var globalSchedules: [CompanionScheduleSnapshot]?
    /// Explicit task-first projects; nil means this Mac does not support iPhone session creation.
    public var newSessionProjects: [CompanionSessionProject]?
    /// Workflow orders, separate from session checklists; absent on older hosts.
    public var workflowTasks: [CompanionWorkflowTask]?
    /// The Mac's completion archive, newest first; absent on older hosts and when it is empty.
    public var completions: CompanionCompletionDigest?
    /// Every account's quota windows, from the dashboard's rows (TC#131); absent on older hosts.
    public var quotas: CompanionQuotaDigest?

    public init(
        isEnabled: Bool, mode: CompanionOrchestrationMode, isPaused: Bool, supervisedSessionIDs: [UUID],
        quota: Double?, tokensToday: Int?, delegations: [Delegation], overlaps: [Overlap],
    ) {
        self.isEnabled = isEnabled
        self.mode = mode
        self.isPaused = isPaused
        self.supervisedSessionIDs = supervisedSessionIDs
        self.quota = quota
        self.tokensToday = tokensToday
        self.delegations = delegations
        self.overlaps = overlaps
    }

    public var itemID: String {
        "orchestrator"
    }
}
