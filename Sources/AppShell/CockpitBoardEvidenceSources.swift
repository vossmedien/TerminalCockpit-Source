import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import GitWorkspaceAdapter
import OrchestrationFeature
import ProjectFeature
import ReleaseChannelFeature

/// Main-actor state the collector reads off the main thread: the workflow rows (contract revision,
/// stage evidence, assessments) and the registered project folders. The root view refreshes it in the
/// 60 s board slot; until then nothing is proven from it.
struct CockpitBoardEvidenceSnapshot: Sendable {
    var rows: [WorkflowTaskProjection] = []
    var folders: [String] = []
    /// Each session's working directory by its lowercased ID: a worker's own worktree.
    var workerPaths: [String: String] = [:]
}

final class CockpitBoardEvidenceContext: @unchecked Sendable {
    static let shared = CockpitBoardEvidenceContext()
    private let lock = NSLock()
    private var stored = CockpitBoardEvidenceSnapshot()

    var snapshot: CockpitBoardEvidenceSnapshot {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Facts about one bound delegation, read from the workflow contract and the lead handback. Pure.
enum CockpitBoardDelegationFacts {
    /// The bound session's task: exactly one live task, or exactly one native-goal task; else nil (never a guess).
    static func row(for binding: BoardWorkBinding, in rows: [WorkflowTaskProjection]) -> WorkflowTaskProjection? {
        let own = rows.filter {
            !$0.task.isArchived
                && $0.owner?.sessionID.rawValue.uuidString.caseInsensitiveCompare(binding.sessionID) == .orderedSame
        }
        if own.count == 1 {
            return own[0]
        }
        let goals = own.filter { $0.task.source.kind == .nativeGoal }
        return goals.count == 1 ? goals[0] : nil
    }

    static func isCommit(_ text: String) -> Bool {
        text.utf8.count == 40 && text.utf8.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }

    /// The board's candidate for a commit: its first 12 characters.
    static func candidate(of commit: String) -> String {
        String(commit.prefix(12))
    }

    /// The visible-test evidence of the current contract revision, as recorded.
    static func visibleCandidate(_ row: WorkflowTaskProjection) -> String? {
        (row.task.workflow?.evidence ?? []).last {
            $0.stage == .visibleTest && $0.revision == row.contractRevision && $0.candidate != nil
        }?.candidate?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A recorded commit prefix of at least 7 characters that `commit` starts with names that commit.
    static func e2eCandidate(row: WorkflowTaskProjection, commit: String) -> String? {
        guard let recorded = visibleCandidate(row), !recorded.isEmpty else { return nil }
        if recorded.count >= 7, recorded.allSatisfy(\.isHexDigit), commit.hasPrefix(recorded.lowercased()) {
            return candidate(of: commit)
        }
        return recorded
    }

    /// A goal-less worker's E2E proof (TC#34): its newest recorded `cockpit_lead_decision` (desk receipt `done`,
    /// so the app checked the deciding session is the project's lead) on exactly `commit` is `accepted` and names
    /// a visible check in its evidence. A decision on another commit never counts, so a new commit drops it, and a
    /// later decision on the same commit replaces it. Refused or unclaimed requests prove nothing.
    static func leadE2ECandidate(_ delegationID: String, commit: String, decisions: [InboxActionReceipt]) -> String? {
        let own = decisions.filter {
            $0.phase == .done && $0.request.action == .leadDecision
                && $0.request.leadDecision?.workPackageID == nil
                && $0.request.leadDecision?.delegationID == delegationID
                && $0.request.leadDecision?.sourceRevision == commit
        }
        guard let newest = own.max(by: { $0.request.createdAt < $1.request.createdAt })?.request.leadDecision,
              newest.outcome == .accepted, newest.evidence.contains(where: isVisibleCheck) else { return nil }
        return candidate(of: commit)
    }

    /// Fallback commit when neither handback nor worktree/receipt stored one: newest accepted decision's 40-hex
    /// revision.
    static func acceptedCommit(_ delegationID: String, decisions: [InboxActionReceipt]) -> String? {
        let own = decisions.filter {
            $0.phase == .done && $0.request.action == .leadDecision
                && $0.request.leadDecision?.workPackageID == nil
                && $0.request.leadDecision?.delegationID == delegationID
                && $0.request.leadDecision?.outcome == .accepted
                && ($0.request.leadDecision.map { isCommit($0.sourceRevision) } == true)
        }
        return own.max(by: { $0.request.createdAt < $1.request.createdAt })?.request.leadDecision?.sourceRevision
    }

    /// An evidence line that reports an executed visible check, as the report convention writes it
    /// ("Sichtbeleg: <Journey> | <Kandidat> | <Ergebnis>") or as "Sichtprüfung:"/"E2E:" (TC#330: rejects
    /// open/pending/unexecuted/failed lines).
    static func isVisibleCheck(_ line: String) -> Bool {
        BoardVisibleCheck.isExecuted(line)
    }

    /// ADR 0048: the contract is classified and no required stage is missing, stale or not independent.
    static func stagesProven(row: WorkflowTaskProjection) -> Bool {
        row.quality.isClassified && !row.acceptanceBlockers.contains {
            switch $0 {
            case .stageMissing, .stageStale, .reviewNotIndependent: true
            default: false
            }
        }
    }

    /// The newest handback of the delegation; its `sourceRevision` is the commit the lead reviews.
    static func handback(
        _ delegationID: String, in observation: DelegationCompletionObservation,
    ) -> LeadHandbackReceipt? {
        (observation.handbacks + observation.settledHandbacks)
            .filter { $0.delegationID == delegationID }.max { $0.reportedAt < $1.reportedAt }
    }
}

/// Git and release-channel proofs for a commit in a registered project folder. Local refs only: no
/// `fetch` and no network, so `origin/<default>` is as current as the last fetch of that checkout.
struct CockpitBoardRepositoryProof: Sendable {
    let executor: any GitCommandExecuting

    func isAncestor(_ commit: String, of revision: String, in repository: URL) async -> Bool {
        let result = try? await GitWorkspaceService(executor: executor)
            .command(repository, ["merge-base", "--is-ancestor", commit, revision])
        return result?.status == 0
    }

    /// The HEAD of a worker's own checkout once the worker committed there; nil for the project folder
    /// itself, whose HEAD is no one's report, and for a checkout still at the commit it started from.
    /// Ceiling: "started from" is the oldest entry of the checkout's HEAD reflog, so an expired reflog
    /// (90 days by default) proves no work and gives nil, the safe side.
    func workerHead(at worktree: URL, project: URL) async -> String? {
        let service = GitWorkspaceService(executor: executor)
        guard worktree.resolvingSymlinksInPath().path != project.resolvingSymlinksInPath().path,
              let head = await output(service, worktree, ["rev-parse", "--verify", "HEAD"]),
              CockpitBoardDelegationFacts.isCommit(head),
              let start = await output(service, worktree, ["reflog", "--format=%H", "HEAD"])?
              .split(separator: "\n").last, String(start) != head
        else { return nil }
        return head
    }

    private func output(_ service: GitWorkspaceService, _ directory: URL, _ arguments: [String]) async -> String? {
        guard let result = try? await service.command(directory, arguments), result.status == 0 else { return nil }
        return String(bytes: result.stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func mergedToRemoteDefault(_ commit: String, in repository: URL) async -> Bool {
        let service = GitWorkspaceService(executor: executor)
        guard let base = try? await GitParallelWork.defaultBranch(in: repository, service: service) else {
            return false
        }
        return await isAncestor(commit, of: "refs/remotes/origin/" + base, in: repository)
    }

    /// The delivered release candidate of the project's channel whose revision has the commit as ancestor.
    /// A `recorded` "Geliefert in" stays the first delivery (`earlier`) while its revision contains the commit
    /// and is delivered history (an ancestor of the current delivered revision), so a later build neither
    /// renames it nor restarts the review period. A hand-typed label without such a revision is no proof.
    /// `at` is the current candidate's delivery time; the channel keeps no older one.
    /// Ceiling: a hand-typed label whose revision lies between the commit and the current delivery passes as
    /// earlier delivery; it changes only the shown build and the period start, never whether it was delivered.
    /// Upgrade path: a delivery history in the release channel to check the label against.
    func delivery(
        of commit: String, in repository: URL, recorded: String? = nil,
    ) async -> (label: String, at: Date, earlier: Bool)? {
        let state = await Task.detached { try? ReleaseChannelStore.locate(repository).read() }.value
        guard let candidate = state?.candidate, candidate.phase == .delivered,
              let revision = candidate.deliveredRevision, CockpitBoardDelegationFacts.isCommit(revision),
              await isAncestor(commit, of: revision, in: repository) else { return nil }
        let current = "\(candidate.label) (\(revision.prefix(8)))"
        guard let recorded, let earlier = Self.revision(in: recorded), !revision.hasPrefix(earlier),
              await isAncestor(commit, of: earlier, in: repository),
              await isAncestor(earlier, of: revision, in: repository)
        else { return (current, candidate.updatedAt, false) }
        return (recorded, candidate.updatedAt, true)
    }

    /// The abbreviated revision a written label ends with: "1855 (9828d6d6)" gives "9828d6d6".
    static func revision(in label: String) -> String? {
        guard label.hasSuffix(")"), let open = label.lastIndex(of: "(") else { return nil }
        let inner = label[label.index(after: open) ..< label.index(before: label.endIndex)].lowercased()
        return inner.count >= 7 && inner.count <= 40 && inner.allSatisfy(\.isHexDigit) ? inner : nil
    }
}

/// The commit of a reported Claude or OpenCode worker, which has no handback. Its own worktree's HEAD while
/// that proves own work (`workerHead`), noted on the delegation receipt each time it is seen; once the worktree
/// is gone (cleaned up after delivery), the receipt's noted commit. Noted at the report
/// (`noteReportedWorkerCommit`) and at every board check that still sees the worktree; a registered project
/// folder is never a worker's worktree. Ceilings: a worktree removed before either saw it leaves no commit, as
/// before; the receipt is read-modify-written without a lock shared with its other writers, so a write racing
/// within the same instant may drop one field (the inbox's existing receipt contract).
enum CockpitBoardWorkerCommit {
    static func resolve(
        _ delegationID: String, worktree: String?, project: String?, folders: [String], inbox: DelegationInbox,
        proof: CockpitBoardRepositoryProof,
    ) async -> String? {
        guard let receipt = inbox.externalReceipt(id: delegationID), receipt.state == .reported else { return nil }
        if let worktree, let project, !folders.contains(worktree), let head = await proof.workerHead(
            at: URL(fileURLWithPath: worktree), project: URL(fileURLWithPath: project),
        ) {
            inbox.noteWorkerCommit(id: delegationID, commit: head)
            return head
        }
        return receipt.workerCommit.flatMap { CockpitBoardDelegationFacts.isCommit($0) ? $0 : nil }
    }
}

/// The inbox decision desk's receipts (`Inbox Decisions/action-*.json`), where `cockpit_lead_decision` keeps every
/// request with its reviewed commit and evidence. Each file is decoded only while changed (`InboxReceiptCache`,
/// shared with the desk's own poll). Ceiling: every receipt is listed per item; a per-delegation index would be the
/// upgrade once the desk grows far beyond its current few hundred files.
enum CockpitBoardLeadDecisions {
    static func receipts(in inbox: DelegationInbox) -> [InboxActionReceipt] {
        let directory = InboxDecisionDesk(inbox: inbox).directory
        let names = (try? InboxListingCache.shared.names(in: directory)) ?? []
        return names.filter { $0.hasPrefix("action-") && $0.hasSuffix(".json") }.compactMap { name in
            let decode: (URL) -> InboxActionReceipt?? = { url in
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                return .some(try? decoder.decode(InboxActionReceipt.self, from: Data(contentsOf: url)))
            }
            let cached: InboxActionReceipt?? = try? InboxReceiptCache.shared.value(
                at: directory.appending(path: name), decode: decode,
            )
            return cached ?? nil
        }
    }

    /// TC#258: a lead's recorded verdicts on the ticket alone (`isTicketVerdict`, desk receipt `done`), newest first.
    /// A delegation's TC#202 decision with `ticket` binds instead and is read through its binding.
    static func ticketVerdicts(_ issue: Int, decisions: [InboxActionReceipt]) -> [InboxLeadDecision] {
        decisions.filter {
            $0.phase == .done && $0.request.action == .leadDecision
                && $0.request.leadDecision?.isTicketVerdict == true && $0.request.leadDecision?.boardIssue == issue
        }.sorted { $0.request.createdAt > $1.request.createdAt }.compactMap(\.request.leadDecision)
    }

    /// The commit of the newest verdict on `issue` whose commit is `merged` in the item's own repository, when it is
    /// `accepted` and names a visible check; nil otherwise, so a later change request takes it back. Issue numbers
    /// carry no repository: a verdict on another repository's issue of the same number is passed over, never
    /// counted and never in the way.
    static func ticketVerdict(
        _ issue: Int, decisions: [InboxActionReceipt], merged: @Sendable (String) async -> Bool,
    ) async -> String? {
        for verdict in ticketVerdicts(issue, decisions: decisions)
            where CockpitBoardDelegationFacts.isCommit(verdict.sourceRevision) {
            guard await merged(verdict.sourceRevision) else { continue }
            let proven = verdict.outcome == .accepted
                && verdict.evidence.contains(where: CockpitBoardDelegationFacts.isVisibleCheck)
            return proven ? verdict.sourceRevision : nil
        }
        return nil
    }

    /// The issues an unbound board item is visited for: those with any `accepted` ticket verdict naming a visible
    /// check; which repository it belongs to, the collector's `ticketVerdict` decides.
    static func decidedTickets(_ decisions: [InboxActionReceipt]) -> Set<Int> {
        let verdicts = decisions.filter { $0.phase == .done }.compactMap(\.request.leadDecision).filter {
            $0.isTicketVerdict && $0.outcome == .accepted
                && $0.evidence.contains(where: CockpitBoardDelegationFacts.isVisibleCheck)
        }
        return Set(verdicts.compactMap(\.boardIssue))
    }
}

extension CockpitRootView {
    /// Notes a just reported worker's own commit while its worktree surely still exists, beside the report's
    /// delivery so its Git calls never delay it.
    /// The receipt is read off the main actor (build 1909: a file read per report and cycle, TC#81 E5f); the
    /// worker's tile is looked up after that read.
    func noteReportedWorkerCommit(_ delegationID: String, in inbox: DelegationInbox) {
        Task {
            guard let receipt = await Task.detached(priority: .utility, operation: {
                inbox.externalReceipt(id: delegationID)
            }).value, receipt.state == .reported,
                let session = receipt.sessionID.flatMap(UUID.init(uuidString:)).map(SessionID.init(rawValue:)),
                let worktree = workspaceSessions.session(session)?.path
            else { return }
            let folders = projectController.listedProjects.map(\.canonicalPath)
            _ = await CockpitBoardWorkerCommit.resolve(
                delegationID, worktree: worktree, project: receipt.workingDirectory, folders: folders, inbox: inbox,
                proof: CockpitBoardRepositoryProof(executor: GitProcessExecutor()),
            )
        }
    }
}
