import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import GitWorkspaceAdapter
import ProjectFeature

/// Evidence is tied to the latest handback for this worker or its own worktree/recorded commit.
/// A visible check only counts for the current contract and commit. A ticket verdict can also prove
/// a merged descendant, but stage proofs do not transfer across revisions. A ticket without a binding
/// needs its own verified verdict. Only the user confirms a ticket.
/// A report, lead decision or handback may declare completion. Acceptance without a visible check
/// remains distinct (TC#388). The delegation receipt carries the correction budget.
/// The first build containing that commit determines delivery. See periodStart for the AC-6 clock.
struct CockpitBoardEvidenceCollector: BoardEvidenceCollecting {
    var inbox: DelegationInbox = .standard
    var context: CockpitBoardEvidenceContext = .shared
    var git: any GitCommandExecuting = GitProcessExecutor()
    var clock: CockpitBoardReviewClock = .shared
    /// The board pulse reads stored proofs only, against the last installed channel revision.
    var pulseDelivery: String?

    func evidence(for item: BoardItem) async -> BoardEvidence {
        // Any receipt: a board start's carries the external agent ID `board-start`, which `sessionReceipt` skips.
        let receipt = item.binding.flatMap { inbox.externalReceipt(id: $0.delegationID) }
        let rounds = receipt?.cost?.correctionRounds ?? item.reviewRound
        let evidence = BoardEvidence(currentCandidate: item.candidate, correctionRounds: rounds)
        let snapshot = context.snapshot
        let folder = await projectFolder(for: item, snapshot: snapshot)
        let proof = CockpitBoardRepositoryProof(executor: git)
        guard let binding = item.binding else {
            return await ticketEvidence(item, evidence: evidence, folder: folder, proof: proof)
        }
        guard let handbacks = try? await inbox.latestLeadHandbacks() else { return evidence }
        let handback = handbacks[binding.delegationID]
        if pulseDelivery != nil || handback != nil {
            guard receipt?.id == binding.delegationID,
                  receipt?.sessionID?.lowercased() == binding.sessionID.lowercased(),
                  handback?.matchesBoardWorker(receipt) != false else { return evidence }
        }
        let decisions = await Task.detached { [inbox] in CockpitBoardLeadDecisions.receipts(in: inbox) }.value
        let resolved = await linkedCommit(
            binding, handback: handback, snapshot: snapshot, folder: folder, proof: proof,
        )
        guard let commit = resolved?.commit
            ?? CockpitBoardDelegationFacts.acceptedCommit(binding.delegationID, decisions: decisions) else {
            return await ticketEvidence(item, evidence: evidence, folder: folder, proof: proof)
        }
        var bound = evidence
        let decision = Self.leadDecision(binding.delegationID, commit: commit, decisions: decisions)
        bound.completesTicket = BoardTicketCompletion.structured(
            lead: decision?.completesTicket, report: receipt?.report?.completesTicket,
            reportCommitMatches: receipt?.workerCommit == commit,
        ) ?? Self.declaresCompletion(
            report: receipt?.report.map { [$0.summary, $0.nextStep ?? ""].joined(separator: "\n") },
            handback: resolved?.evidence ?? [], decision: decision,
        )
        bound.acceptedWithoutVisibleCheck = decision.map {
            $0.outcome == .accepted && !$0.evidence.contains(where: CockpitBoardDelegationFacts.isVisibleCheck)
        } ?? false
        return await resolveBoundEvidence(
            item: item, binding: binding, commit: commit, decisions: decisions,
            snapshot: snapshot, folder: folder, proof: proof, base: bound,
        )
    }

    private func projectFolder(for item: BoardItem, snapshot: CockpitBoardEvidenceSnapshot) async -> String? {
        let repository = item.reference.repository
        let adapter = await MainActor.run { CockpitBoardComposition.shared.connectedAdapter }
        let aliases = await adapter?.knownNames(of: repository) ?? []
        return await Task.detached {
            CockpitBoardStart.folder(for: repository, aliases: aliases, in: snapshot.folders)
        }.value
    }

    /// The lead's newest recorded decision on exactly `commit` of the delegation (desk receipt `done`).
    static func leadDecision(
        _ delegationID: String, commit: String, decisions: [InboxActionReceipt],
    ) -> InboxLeadDecision? {
        decisions.filter {
            $0.phase == .done && $0.request.action == .leadDecision
                && $0.request.leadDecision?.delegationID == delegationID
                && $0.request.leadDecision?.sourceRevision == commit
        }.max { $0.request.createdAt < $1.request.createdAt }?.request.leadDecision
    }

    /// TC#364: the texts that may declare the ticket done, from the worker's report, the handback and the lead.
    static func declaresCompletion(report: String?, handback: [String], decision: InboxLeadDecision?) -> Bool {
        let lead = decision.map { [$0.reason, $0.nextAction] + $0.evidence } ?? []
        guard !BoardTicketCompletion.isDenied(in: lead) else { return false }
        return BoardTicketCompletion.isDeclared(in: [report].compactMap(\.self) + handback + lead)
    }

    private func resolveBoundEvidence(
        item: BoardItem, binding: BoardWorkBinding, commit: String, decisions: [InboxActionReceipt],
        snapshot: CockpitBoardEvidenceSnapshot, folder: String?, proof: CockpitBoardRepositoryProof,
        base: BoardEvidence,
    ) async -> BoardEvidence {
        var evidence = base
        evidence.currentCandidate = CockpitBoardDelegationFacts.candidate(of: commit)
        if let row = CockpitBoardDelegationFacts.row(for: binding, in: snapshot.rows) {
            evidence.e2eCandidate = CockpitBoardDelegationFacts.e2eCandidate(row: row, commit: commit)
            evidence.requiredStagesProven = CockpitBoardDelegationFacts.stagesProven(row: row)
        }
        if evidence.e2eCandidate == nil {
            evidence.e2eCandidate = CockpitBoardDelegationFacts.leadE2ECandidate(
                binding.delegationID, commit: commit, decisions: decisions,
            )
        }
        guard let folder else { return evidence }
        let url = URL(fileURLWithPath: folder)
        evidence.mergedToRemoteDefault = await proof.mergedToRemoteDefault(commit, in: url)
        if evidence.e2eCandidate == nil {
            let ticketProof = await ticketEvidence(
                item, evidence: evidence, folder: folder, proof: proof, including: commit,
            )
            if ticketProof.hasE2EForCurrentCandidate {
                evidence = ticketProof
            }
        } else if evidence.mergedToRemoteDefault {
            await addDelivery(of: commit, for: item, in: url, proof: proof, to: &evidence)
        }
        return evidence
    }

    /// TC#258: an unbound item's proofs from its lead's ticket verdict; nothing while the verdict's commit is not
    /// merged in the item's own repository folder (a verdict on another repository's issue of the same number).
    func ticketEvidence(
        _ item: BoardItem, evidence: BoardEvidence, folder: String?, proof: CockpitBoardRepositoryProof,
        including boundCommit: String? = nil,
    ) async -> BoardEvidence {
        guard let folder else { return evidence }
        let decisions = await Task.detached { [inbox] in CockpitBoardLeadDecisions.receipts(in: inbox) }.value
        let url = URL(fileURLWithPath: folder)
        guard let commit = await CockpitBoardLeadDecisions.ticketVerdict(
            item.reference.number, decisions: decisions, merged: { await proof.mergedToRemoteDefault($0, in: url) },
        ) else { return evidence }
        // A later integrated revision can supersede the handback. An older verdict cannot prove its correction.
        if let boundCommit, boundCommit != commit,
           await !(proof.isAncestor(boundCommit, of: commit, in: url)) {
            return evidence
        }
        var proven = Self.ticketVerdictEvidence(evidence, commit: commit)
        proven.includedBoundCandidate = boundCommit.map { CockpitBoardDelegationFacts.candidate(of: $0) }
        await addDelivery(of: commit, for: item, in: url, proof: proof, to: &proven)
        return proven
    }

    static func ticketVerdictEvidence(_ evidence: BoardEvidence, commit: String) -> BoardEvidence {
        var proven = evidence
        proven.currentCandidate = CockpitBoardDelegationFacts.candidate(of: commit)
        proven.e2eCandidate = proven.currentCandidate
        proven.mergedToRemoteDefault = true
        // The verdict proves a visible check. Only stages for the very same commit can carry over.
        proven.acceptedWithoutVisibleCheck = false
        proven.requiredStagesProven = evidence.requiredStagesProven
            && evidence.currentCandidate == proven.currentCandidate
        proven.completesTicket = true
        return proven
    }

    private func addDelivery(
        of commit: String, for item: BoardItem, in url: URL, proof: CockpitBoardRepositoryProof,
        to evidence: inout BoardEvidence,
    ) async {
        if let pulseDelivery {
            evidence.deliveredIn = await Self.validatedPulseDelivery(
                pulseDelivery, for: commit, recorded: item.deliveredIn, in: url, proof: proof,
            )
            return
        }
        guard let delivery = await proof.delivery(of: commit, in: url, recorded: item.deliveredIn) else { return }
        let candidate = evidence.currentCandidate
        evidence.deliveredIn = delivery.label
        evidence.deliveredAt = Self.periodStart(column: item.column, delivery: delivery) {
            clock.start(of: item.reference, candidate: candidate)
        }
    }

    /// Check the installed revision first, then retain a first-delivery label only if it leads to that revision.
    static func validatedPulseDelivery(
        _ pulseDelivery: String, for commit: String, recorded: String?, in repository: URL,
        proof: CockpitBoardRepositoryProof,
    ) async -> String? {
        guard CockpitBoardDelegationFacts.isCommit(pulseDelivery),
              await proof.isAncestor(commit, of: pulseDelivery, in: repository) else { return nil }
        guard let recorded, let revision = CockpitBoardRepositoryProof.revision(in: recorded),
              !pulseDelivery.hasPrefix(revision),
              await proof.isAncestor(commit, of: revision, in: repository),
              await proof.isAncestor(revision, of: pulseDelivery, in: repository) else { return pulseDelivery }
        return recorded
    }

    /// Where the review period (AC-6) starts. In "Bitte prüfen" the later of delivery and first sight there.
    /// An earlier delivery has no time of its own (the channel keeps only the current candidate), so in the
    /// columns the period decides ("Bitte prüfen", "Erledigt") its first sight stands in; the current build's
    /// time would move the period with every build and reopen an item closed by it.
    static func periodStart(
        column: BoardColumn, delivery: (label: String, at: Date, earlier: Bool), firstSight: () -> Date,
    ) -> Date {
        switch column {
        case .bittePruefen where delivery.earlier, .erledigt where delivery.earlier: firstSight()
        case .bittePruefen: max(delivery.at, firstSight())
        default: delivery.at
        }
    }

    private func linkedCommit(
        _ binding: BoardWorkBinding, handback: LeadHandbackReceipt?, snapshot: CockpitBoardEvidenceSnapshot,
        folder: String?, proof: CockpitBoardRepositoryProof,
    ) async -> (commit: String, evidence: [String])? {
        if let handback {
            return (handback.sourceRevision, handback.evidence)
        }
        if pulseDelivery != nil {
            guard let receipt = inbox.externalReceipt(id: binding.delegationID),
                  receipt.sessionID?.lowercased() == binding.sessionID.lowercased(),
                  let commit = receipt.workerCommit, CockpitBoardDelegationFacts.isCommit(commit)
            else { return nil }
            return (commit, [])
        }
        return await CockpitBoardWorkerCommit.resolve(
            binding.delegationID, worktree: snapshot.workerPaths[binding.sessionID.lowercased()], project: folder,
            folders: snapshot.folders, inbox: inbox, proof: proof,
        ).map { ($0, []) }
    }
}

/// When the cockpit first saw an item in "Bitte prüfen" with its delivered commit: the review period (AC-6) runs
/// from there, not from the delivery. Keyed by issue alone and kept in `CockpitBoardReviewStarts`, so neither a
/// restart nor a new candidate restarts it (TC#257); only `forget` does, once the item is back in work.
/// Writes are synchronous and small (one line per reviewed issue) and happen only when the book changes.
/// A test runner never touches the app's book: its shared clock keeps the starts in memory.
final class CockpitBoardReviewClock: @unchecked Sendable {
    static let shared = CockpitBoardReviewClock(file: defaultFile())
    private let lock = NSLock()
    private let file: URL?
    private var book: CockpitBoardReviewStarts?

    init(file: URL?) {
        self.file = file
    }

    static func defaultFile(
        _ environment: [String: String] = ProcessInfo.processInfo.environment,
        processName: String = ProcessInfo.processInfo.processName,
    ) -> URL? {
        let testRunner = ["xctest", "swiftpm-testing-helper"].contains(processName)
            || environment["XCTestConfigurationFilePath"] != nil || environment["XCTestSessionIdentifier"] != nil
        return testRunner ? nil : OpenCodeSessionSupport.applicationSupport.appending(path: "board-review-starts.json")
    }

    /// The candidate no longer keys the start: a later build must not move the period.
    func start(of reference: BoardIssueReference, candidate _: String?, now: Date = Date()) -> Date {
        lock.withLock {
            var book = loaded()
            if let known = book.start(of: reference) {
                return known
            }
            // Whole seconds, so the value read after a restart equals the one returned now.
            let start = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
            book.record(reference, at: start)
            store(book)
            return start
        }
    }

    /// The items left "Bitte prüfen" for work ("Noch kaputt"): their next delivery starts a new period.
    func forget(_ references: [BoardIssueReference]) {
        lock.withLock {
            var book = loaded()
            var removed = false
            for reference in references where book.forget(reference) {
                removed = true
            }
            if removed {
                store(book)
            }
        }
    }

    private func loaded() -> CockpitBoardReviewStarts {
        if let book {
            return book
        }
        let read = CockpitBoardReviewStarts.decoded(from: file.flatMap { try? Data(contentsOf: $0) })
        book = read
        return read
    }

    private func store(_ next: CockpitBoardReviewStarts) {
        book = next
        guard let file else { return }
        do {
            try next.encoded().write(to: file, options: .atomic)
        } catch {
            CockpitOrchestrationLog.logger.error("board review starts not written: \(error, privacy: .public)")
        }
    }
}
