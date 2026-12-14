import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import TerminalSwiftTermAdapter

/// Up to 1615 a full terminal host's queued answer ("start waiting for host resources") ended a
/// planned worker launch as `unknown`, although the host spawned nothing for it (af6624ba, 20.10.).
/// Once per app run each such receipt is settled on its own evidence: declined, so it may be sent
/// again, only when nothing of its worker exists; otherwise it stays unknown.
enum CockpitHostQueuedStartRecovery {
    @MainActor static var checked = false
    /// The host's no-spawn answer as those versions stored it in the receipt's reason.
    static let hostQueuedAnswer = "start waiting for host resources"
    /// The journal detail this recovery writes; an interrupted pass resumes from it.
    static let settledDetail = "Kein Workerprozess gestartet: der Terminal-Host hatte den Start nur eingereiht."

    static func isSettledByRecovery(_ journal: NativeInstructionReceipt) -> Bool {
        journal.phase == .failed && journal.launchState == .unknown && journal.detail == settledDetail
    }

    static func isCandidate(_ receipt: ExternalDelegationReceipt) -> Bool {
        receipt.state == .unknown && receipt.sessionID == nil
            && receipt.reason?.contains(hostQueuedAnswer) == true
    }

    /// Only a Claude worker's tile open is its first process effect; a Codex launch starts its app
    /// server before the terminal, so its thread may exist and it stays unknown.
    static func provesNoStart(
        _ journal: NativeInstructionReceipt, tileExists: Bool, hostKeys: Set<String>,
    ) -> Bool {
        guard let plan = journal.launchPlan, plan.providerIdentifier == WorkerProvider.claude.rawValue,
              journal.launchState == .unknown, journal.phase == .waiting, !tileExists else { return false }
        return !hostKeys.contains("session-" + journal.target.sessionID.rawValue.uuidString)
    }
}

extension CockpitRootView {
    func settleHostQueuedDelegationStarts() async {
        guard !CockpitHostQueuedStartRecovery.checked, !recoveryDecisionGate.holdsAutomaticWork else { return }
        CockpitHostQueuedStartRecovery.checked = true
        let inbox = DelegationInbox.standard
        let candidates = await Task.detached(priority: .utility) {
            inbox.recentReceipts(limit: .max).filter(CockpitHostQueuedStartRecovery.isCandidate)
        }.value
        guard !candidates.isEmpty, let host = TerminalHostClient.bundled() else { return }
        // No host socket proves no hosted process; an unreachable host proves nothing: next run again.
        guard let inventory = try? await Task.detached(priority: .utility, operation: {
            try host.sessionsIfPresent() ?? []
        }).value else {
            CockpitHostQueuedStartRecovery.checked = false
            return
        }
        let keys = Set(inventory.map(\.key))
        for candidate in candidates {
            await settleHostQueuedStart(candidate, hostKeys: keys, inbox: inbox)
        }
    }

    private func settleHostQueuedStart(
        _ candidate: ExternalDelegationReceipt, hostKeys: Set<String>, inbox: DelegationInbox,
    ) async {
        let journal = NativeInstructionJournal.shared
        guard let record = try? await journal.lookup("worker-handoff:" + candidate.id) else { return }
        let target = record.receipt.target.sessionID
        let tileExists = workspaceSessions.contains { $0.id == target } || runtimeStore.runtime(for: target) != nil
        // A pass interrupted after its journal write resumes with the receipt and the worktree.
        let resumed = CockpitHostQueuedStartRecovery.isSettledByRecovery(record.receipt)
        guard resumed || CockpitHostQueuedStartRecovery.provesNoStart(
            record.receipt, tileExists: tileExists, hostKeys: hostKeys,
        ) else { return }
        if !resumed {
            guard await (try? journal.transition(
                record.receipt.intentID, to: .failed, detail: CockpitHostQueuedStartRecovery.settledDetail,
                expectedReceipt: record.receipt,
            )) != nil else { return }
        }
        guard var receipt = inbox.externalReceipt(id: candidate.id), receipt.state == .unknown else { return }
        receipt.state = .declined
        receipt.reason = String(
            localized: """
            Nicht gestartet: Der Terminal-Host hatte den Start nur eingereiht, es lief nie ein Workerprozess. \
            Neu senden mit cockpit_delegate ist erlaubt.
            """,
            bundle: .main,
        )
        Self.saveExternalReceipt(&receipt, in: inbox)
        CockpitOrchestrationLog.logger.notice(
            "delegation \(candidate.id, privacy: .public) host-queued start settled as not started",
        )
        if let plan = record.receipt.launchPlan, let branch = plan.branch,
           let project = projectController.listedProjects.first(where: { $0.id == record.receipt.target.projectID }) {
            await removeUntouchedWorkerWorktree(
                plan.workingDirectory,
                branch: branch,
                repository: project.canonicalPath,
            )
        }
    }
}
