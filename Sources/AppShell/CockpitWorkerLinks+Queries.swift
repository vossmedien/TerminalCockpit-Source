import CoreDomain
import Foundation
import OrchestrationFeature

/// A session the coordinator started to work for another one; its result goes back there.
struct WorkerLink: Codable, Equatable {
    static let defaultTimeLimit: TimeInterval = 2 * 60 * 60

    let parent: SessionID
    let delegationID: String
    let provider: String
    let worktree: String?
    let startedAt: Date
    var reported = false
    /// Missing for links saved before the delegation contract existed.
    var projectID: ProjectID?
    var branch: String?
    var contract: DelegationContract?
    var deadline: Date?
    var outcome: DelegationOutcome?
    /// The worker session's own tokens and model when it reported.
    var cost: TokenUsage?
    var model: String?
    /// Its branch reached the project's main line.
    var accepted: Bool?
    var reportedAt: Date?
    var handoff: WorkerHandoffBinding?
    /// The applied task class (Jev's, else the lead's); decides the compaction window.
    var taskClass: DelegationTaskClass?
    /// The delegator's placement wish; a relaunch keeps it so a local worker stays here.
    var placement: DelegationPlacement?
    /// The app moved this worker's tile out of its removed folder (`adoptingFallbackWorkingDirectory`, TC#107).
    var relocation: WorkerRelocation?

    /// Claude, OpenCode and Antigravity workers have no Codex native Goal creation binding, so their
    /// report stays text: no lead handback, the precheck rides in the text and the lead's decision is measured.
    var reportsAsText: Bool {
        provider == "claude" || provider == "opencode" || provider == "antigravity"
    }

    /// The folder the worker was launched in, for its tile now in `directory`: the recorded relocation maps
    /// its replacement back, so the launch and its lead stay bound (TC#107). Any other folder stays itself.
    func launchDirectory(of directory: String) -> String {
        relocation.map { $0.to == directory ? $0.from : directory } ?? directory
    }

    var isOverdue: Bool {
        Date() > (deadline ?? startedAt.addingTimeInterval(Self.defaultTimeLimit))
    }

    /// The worker works in `directory` under this launch: its own worktree, or, as a branchless worker
    /// in the main checkout (`bindWorker` keeps `worktree` nil there), the launch's own directory. Before
    /// TC#148 such a worker's reports and notes never found an authority (`nil == path`): 58 links
    /// since 16.11.2026, none reported, their leads idle with the files waiting.
    func worksIn(_ directory: String, launchedAt plan: NativeInstructionLaunchPlan) -> Bool {
        if let worktree {
            return worktree == directory
        }
        return branch == nil && plan.branch == nil && plan.workingDirectory == directory
    }
}

/// A requested worker awaiting the existing approval rule.
struct PendingDelegation: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let requester: SessionID
    let requesterTitle: String
    let task: String
    var action: OrchestratorAction
    let answer: String
    var projectLead: CockpitProjectLeadDelegationSource?
}

extension CockpitWorkerLinks {
    /// Accepted worker changes with their cost, newest first.
    var acceptedChanges: [WorkerLink] {
        links.values.filter { $0.accepted == true }
            .sorted { ($0.reportedAt ?? $0.startedAt) > ($1.reportedAt ?? $1.startedAt) }
    }

    /// Retains original open-worker claims and adds verified project-move claims.
    /// `released` drops claims of workers that provably stopped writing (`WriterClaimRelease`): only the
    /// released link's own claim (same ID and parent), never a reserved placeholder or another lead's claim.
    func runningWriters(
        in project: ProjectID, openTiles: Set<SessionID>, currentSessions: [WorkspaceSession] = [],
        released: (SessionID, WorkerLink) -> Bool = { _, _ in false },
    ) -> [WorkerAdmission.Running] {
        let ended = links.filter { worker, link in
            openTiles.contains(worker) && !link.reported && link.projectID == project && released(worker, link)
        }.map(\.value)
        return CockpitSessionProjectMoveWriterClaims.preserving(
            in: project, openTiles: openTiles, currentSessions: currentSessions, links: links,
        ).filter { claim in
            claim.reserved || !ended.contains { $0.delegationID == claim.delegationID && $0.parent == claim.parent }
        }
    }

    func workers(of parent: SessionID) -> [SessionID] {
        links.filter { $0.value.parent == parent }.map(\.key)
    }

    /// An indexed hit is checked against `links`; a miss indexes again. The report cycle asked several
    /// times per report and scanned every link each time (build 1909: 14 main-thread samples, TC#81 E5f).
    func worker(for delegationID: String) -> SessionID? {
        if let worker = delegationIndex[delegationID], links[worker]?.delegationID == delegationID {
            return worker
        }
        var index: [String: SessionID] = [:]
        for (worker, link) in links where index[link.delegationID] == nil {
            index[link.delegationID] = worker
        }
        delegationIndex = index
        return index[delegationID]
    }

    func sender(of text: String, for session: SessionID) -> SessionInputSender {
        queuedInputs[session]?.first(where: { $0.text == text })?.sender ?? .user
    }

    /// Mirrors persisted `placement == .local` tile IDs for synchronous OpenCode placement (TC#205).
    func syncLocalPlacements(defaults: UserDefaults) {
        guard defaults === UserDefaults.cockpit else { return }
        var ids = Set(links.filter { $0.value.placement == .local }.keys)
        ids.formUnion(externalLinks.filter { $0.value.placement == .local }.keys)
        for worker in CockpitOrchestratorWorkers.all(defaults).values where worker.placement == .local {
            if let tile = worker.tile {
                ids.insert(SessionID(rawValue: tile))
            }
        }
        CockpitRemoteWorkers.localTileMirror.replace(with: ids)
    }
}

/// Only the app writes it, when it moves the worker's tile out of its launch folder: the fallback adoption of a
/// removed folder, or the operator's folder repair.
struct WorkerRelocation: Codable, Equatable {
    let from: String
    let to: String
}
