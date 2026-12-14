import CoreDomain
import Foundation

/// Existing provider goal driver metadata; the journal remains the dispatch/start authority.
struct WorkerHandoffBinding: Codable, Equatable {
    let intentID: String
    let goal: String?
    var goalConfigured: Bool?
}

/// A worker the orchestrator started itself, without a session to report back to. Its report goes
/// into the orchestrator's chat; without this record it was dropped as a repeat (470841e6, 29.09.).
struct OrchestratorWorker: Codable, Equatable {
    let provider: String
    let worktree: String
    let branch: String?
    /// The worker's tile and start, so an end without a report still reaches the chat.
    var tile: UUID?
    var startedAt: Date?
    /// A project-independent chat (ADR 0026): every report of it reaches the orchestrator's chat, and
    /// its record stays until the user deletes the chat. Absent in records of older builds.
    var isChat: Bool?
    /// A chat the orchestrator started (`chat_starten`), not one the user opened. Absent in records
    /// of older builds and in the user's own chats.
    var byOrchestrator: Bool?
    var handoff: WorkerHandoffBinding?
    /// Set only for a newly created worker under pinned-report retention; legacy/recovered
    /// bindings cannot prove that a missing history entry was never accepted.
    var retainsPendingReportHistory: Bool?
    /// The applied task class of an unlinked worker; it keeps its compaction window after a restart.
    var taskClass: DelegationTaskClass?
    /// The delegator's placement wish; kept across runtime switches and app restarts (TC#205).
    var placement: DelegationPlacement?

    init(provider: String, worktree: String, branch: String?, tile: SessionID? = nil, startedAt: Date = Date()) {
        self.provider = provider
        self.worktree = worktree
        self.branch = branch
        self.tile = tile?.rawValue
        self.startedAt = tile == nil ? nil : startedAt
    }

    /// Every worker of this record is the orchestrator's; a chat only when it started it.
    var isStartedByOrchestrator: Bool {
        isChat != true || byOrchestrator == true
    }

    var place: String {
        branch.map { "\(worktree) (Branch \($0))" } ?? worktree
    }
}
