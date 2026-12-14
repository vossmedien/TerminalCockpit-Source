import CockpitInboxFeature
import CoreDomain
import Foundation

/// The canvas's five filter groups over the shared status (`SessionStatus`), which alone decides
/// what a session does: the canvas groups it, it never reads the session again.
enum CanvasSessionStatus: String, CaseIterable, Identifiable, Sendable {
    case working
    case idle
    case question
    case stuck
    case stopped

    var id: String {
        rawValue
    }

    init(_ shared: SessionStatus) {
        switch shared {
        case .working, .subagents, .background: self = .working
        case .waiting: self = .question
        case .failed, .blocked, .outOfCredit, .unavailable: self = .stuck
        // A limit resets by itself and asks nothing: open like in the sidebar, not stuck.
        case .ready, .done, .checking, .limited, .paused: self = .idle
        case .stopped, .scopeStopped, .sleeping: self = .stopped
        case .resourceWaiting: self = .idle
        case .resourceUnknown: self = .stuck
        }
    }
}

enum CanvasProvider: String, Sendable {
    case codex = "Codex"
    case claude = "Claude"
    case deepSeek = "DeepSeek"
    case openCode = "OpenCode"
    case antigravity = "Antigravity"

    /// The label of a runtime provider; an unknown future provider falls back to Codex only because
    /// every session the catalog does not recognise runs the Codex CLI.
    init(_ provider: RuntimeProviderID) {
        switch provider {
        case .claude: self = .claude
        case .deepSeek: self = .deepSeek
        case .openCode: self = .openCode
        case .antigravity: self = .antigravity
        default: self = .codex
        }
    }

    var runtimeProvider: RuntimeProviderID {
        switch self {
        case .codex: .codex
        case .claude: .claude
        case .deepSeek: .deepSeek
        case .openCode: .openCode
        case .antigravity: .antigravity
        }
    }
}

struct CanvasSubagent: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let isActive: Bool
}

/// One session as the canvas needs it, read from the Cockpit's live state.
struct CanvasSessionInput: Equatable, Sendable {
    let id: SessionID
    let projectID: ProjectID
    let project: String
    let title: String
    let provider: CanvasProvider
    let model: String
    var reasoningEffort: String?
    var runtimeDetail: String?
    let account: String
    var roleName: String?
    var roleColor: SessionRoleColor?
    /// The filter group of `shared`.
    let status: CanvasSessionStatus
    /// The status every other view shows; the card draws it with the shared ring and word.
    var shared: SessionStatus?
    var goal: String?
    /// Remaining share of the account's current usage window, 0…100.
    var quotaRemaining: Double?
    /// Tokens the session's goal used so far, once recorded.
    var tokensUsed: Int64?
    var subagents: [CanvasSubagent] = []
    var isSupervised = false
    /// What the session is doing right now, in a few calm words instead of terminal text.
    var stateLine: String?
    /// Share of the goal's token budget used, when the goal has one.
    var goalProgress: Double?
    /// The main agent is in a turn at this moment (`shared == .working`).
    var isTurnActive = false
    /// Current observed turn, child or background work; process liveness alone is insufficient.
    var hasActiveWork = false
    /// The session's local process runs right now, as the tile's runtime reports it.
    var isProcessRunning = false
    /// What the session asks the user, when a question of it is open.
    var question: String?
    /// An open permission request of its Claude hook (`ClaudePermissionApprovals`), as its summary.
    var approval: String?
    /// Since when it waits for the user.
    var waitingSince: Date?
    /// The session's last message, for a card without goal or question.
    var lastMessage: String?
    /// The session's own task list, when it keeps one.
    var checklist: SessionChecklist?
}

/// Two running sessions of one repository that change the same files or share one checkout.
struct CanvasOverlap: Equatable, Sendable {
    let first: SessionID
    let second: SessionID
    let files: [String]
    let sharesCheckout: Bool
}

struct CanvasOrchestrator: Equatable, Sendable {
    let model: String?
    let isPaused: Bool
    let isEvaluating: Bool
    let supervised: [SessionID]
}

/// A worker's path from approval to result: approved and started, result reported, result taken
/// over (the worker was closed after it reported).
enum CanvasWorkerState: String, CaseIterable, Sendable {
    case open
    case running
    case reported
    case adopted
}

struct CanvasWorkerCounts: Equatable, Sendable {
    var open = 0
    var running = 0
    var reported = 0
    var adopted = 0

    var total: Int {
        open + running + reported + adopted
    }

    func count(_ state: CanvasWorkerState) -> Int {
        switch state {
        case .open: open
        case .running: running
        case .reported: reported
        case .adopted: adopted
        }
    }
}

struct CanvasDelegation: Equatable, Sendable {
    let provider: String
    let branch: String?
    let worktree: String?
    let state: CanvasWorkerState
}

enum CanvasNodeID: Hashable, Sendable {
    case orchestrator
    case jev
    case session(SessionID)
}

struct CanvasEdge: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        case supervision
        case delegation(CanvasDelegation)
        case overlap(files: [String], sharesCheckout: Bool)
    }

    let from: CanvasNodeID
    let to: CanvasNodeID
    let kind: Kind

    var id: String {
        let tag = switch kind {
        case .supervision: "s"
        case .delegation: "d"
        case .overlap: "o"
        }
        return "\(tag)|\(from)|\(to)"
    }
}

struct CanvasProjectGroup: Equatable, Identifiable, Sendable {
    let id: ProjectID
    let title: String
    let sessions: [CanvasSessionInput]
}

/// A project without a shown session: a chip in the dock „Ruhig“, or „Weitere“ beside a focus.
struct CanvasQuietProject: Equatable, Identifiable, Sendable {
    let id: ProjectID
    let title: String
    var waiting = 0
    var active = 0
}

struct CanvasGraph: Equatable, Sendable {
    var groups: [CanvasProjectGroup] = []
    var orchestrator: CanvasOrchestrator?
    var jev: CanvasJevProjection?
    /// A fixed bubble band keeps node positions stable as messages arrive and expire.
    var hasBubbleSource = false
    var edges: [CanvasEdge] = []
    var workers = CanvasWorkerCounts()
    /// Recent events, newest first.
    var events: [CanvasEvent] = []
    /// Each shown session's Signal state.
    var signals: [SessionID: CanvasSignalState] = [:]
    /// Projects with sessions, none of them shown (the dock).
    var quiet: [CanvasQuietProject] = []

    var sessionCount: Int {
        groups.reduce(0) { $0 + $1.sessions.count }
    }
}
