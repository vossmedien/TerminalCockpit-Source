import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation
import PersistenceAPI
import ProjectFeature

/// What a closing worker leaves behind (user decision 26.10.2026: record completions independently of
/// any session), assembled from what the Cockpit already holds: the worker link, the delegation receipt
/// with its report, the lead's handback and the worktree's Git state. Accounts are names, never secrets.
@MainActor
enum CockpitCompletionRecords {
    struct Facts {
        var session: WorkspaceSession
        var link: WorkerLink?
        var receipt: ExternalDelegationReceipt?
        var handback: LeadHandbackReceipt?
        var branch: String?
        var head: String?
    }

    /// Nil unless the worker reported: a worker closed without a report leaves no completion.
    static func record(_ facts: Facts, now: Date, automatic: Bool, reason: String?) -> WorkerCompletionRecord? {
        let link = facts.link, receipt = facts.receipt, report = facts.receipt?.report
        guard let id = link?.delegationID ?? receipt?.id, link?.reported == true || report != nil else { return nil }
        let outcome = report.flatMap { DelegationOutcome(reported: $0.outcome) } ?? link?.outcome
        var record = WorkerCompletionRecord(
            id: id, project: facts.session.project, title: facts.session.session, result: .init(outcome),
            summary: report?.summary ?? "", origin: link == nil ? "external-worker" : "lead-worker",
            endedAt: link?.reportedAt ?? report?.reportedAt ?? now, closedAt: now,
            closeReason: reason ?? (automatic ? "Automatisch geschlossen" : "Vom Nutzer geschlossen"),
        )
        record.projectID = facts.session.projectID
        record.goal = link?.handoff?.goal ?? receipt?.goal
        record.acceptance = acceptance(facts)
        record.nextStep = report?.nextStep
        record.branch = link?.branch ?? facts.branch
        record.revision = facts.handback?.sourceRevision ?? facts.head
        record.evidence = (facts.handback?.evidence ?? []).prefix(8).map {
            String(ExternalDelegationReceipt.redactedSummary($0).prefix(400))
        }
        record.provider = link?.provider ?? receipt?.provider ?? CockpitInventory.provider(facts.session)
        record.model = link?.model ?? receipt?.model ?? facts.session.model
        record.effort = receipt?.reasoning ?? facts.session.reasoning
        record.account = facts.session.account
        record.sessionID = facts.session.id
        record.threadID = facts.session.threadID
        record.workingDirectory = facts.session.path
        record.startedAt = link?.startedAt
        return record
    }

    /// A worker that never reported but whose worktree went after its integration: the integration is
    /// its result, and the book names that instead of inventing a report.
    static func integratedRemoval(
        _ session: WorkspaceSession, delegationID: String, branch: String?, commit: String?,
        defaultBranch: String?, origin: String, now: Date = Date(),
    ) -> WorkerCompletionRecord {
        let target = defaultBranch.map { "in \($0)" } ?? "im Default-Branch"
        var record = WorkerCompletionRecord(
            id: delegationID, project: session.project, title: session.session, result: .success,
            summary: String(
                localized: "Arbeit ist \(target) enthalten; Worktree und Branch wurden entfernt.",
                bundle: .main,
            ),
            origin: origin, endedAt: now, closedAt: now,
            closeReason: String(localized: "Worktree nach Integration entfernt", bundle: .main),
        )
        record.projectID = session.projectID
        record.acceptance = String(localized: "integriert", bundle: .main)
        record.branch = branch
        record.revision = commit
        record.provider = CockpitInventory.provider(session)
        record.model = session.model
        record.effort = session.reasoning
        record.account = session.account
        record.sessionID = session.id
        record.threadID = session.threadID
        record.workingDirectory = session.path
        return record
    }

    static func acceptance(_ facts: Facts) -> String? {
        if let outcome = facts.handback?.decision?.outcome {
            switch outcome {
            case .accepted: return "vom Lead abgenommen"
            case .changesRequested: return "Lead verlangt Änderungen"
            case .externalDeliveryGate: return "abgenommen, Lieferung extern offen"
            }
        }
        if facts.link?.accepted == true || facts.receipt?.cost?.merged == true {
            return "integriert"
        }
        return facts.receipt?.cost?.leadDecision == "accepted" ? "vom Lead abgenommen" : nil
    }
}

/// Counts saved completions so an open completions page reloads its first page.
@MainActor
@Observable
final class CockpitCompletionFeed {
    static let shared = CockpitCompletionFeed()
    private(set) var revision = 0

    func didSave() {
        revision &+= 1
    }
}

extension CockpitRootView {
    /// Saves the closing worker's completion before its tile closes; a failed save keeps the tile open.
    /// Returns how to take the record back (the previous one, or none) if the close then does not happen;
    /// nil for a session that is no reported worker, which never suspends here.
    func recordWorkerCompletion(
        _ session: WorkspaceSession, automatic: Bool, reason: String?,
    ) async throws -> (@MainActor () async -> Void)? {
        guard let store = persistenceController.completionStore else { return nil }
        let link = CockpitWorkerLinks.shared.links[session.id]
        let id = link.map(\.delegationID) ?? CockpitRemovedWorktrees.delegationID(ofWorktree: session.path)
        guard let id, link?.reported != false else { return nil }
        let (inbox, external) = (DelegationInbox.standard, link == nil)
        let receipt = await Task.detached(priority: .utility) {
            external ? inbox.agentReceipt(id: id) : inbox.sessionReceipt(id: id)
        }.value
        guard link != nil || receipt?.report != nil else { return nil }
        let checkout = try? await GitWorkspaceService(executor: CockpitGitWorkspace.executor)
            .inspect(URL(fileURLWithPath: session.path))
        let facts = CockpitCompletionRecords.Facts(
            session: session, link: link, receipt: receipt,
            handback: CockpitLeadHandbackObservation.receipts.last { $0.delegationID == id },
            branch: checkout?.branch, head: checkout?.head,
        )
        guard let record = CockpitCompletionRecords.record(facts, now: Date(), automatic: automatic, reason: reason)
        else { return nil }
        let previous = try await store.completion(id: id)
        try await store.saveCompletion(record)
        CockpitCompletionFeed.shared.didSave()
        CockpitOrchestrationLog.logger.notice("completion recorded for worker \(id, privacy: .public)")
        // Only this close's own record is taken back: a close that saved meanwhile keeps its record.
        return {
            guard await (try? store.completion(id: id)) == record else { return }
            if let previous {
                try? await store.saveCompletion(previous)
            } else {
                try? await store.removeCompletion(id: id)
            }
            CockpitCompletionFeed.shared.didSave()
        }
    }

    /// Saves a non-worker session's completion before its tile closes; returns how to take it back.
    func recordSessionCompletion(_ record: WorkerCompletionRecord) async throws -> (@MainActor () async -> Void)? {
        guard let store = persistenceController.completionStore else { return nil }
        try await store.saveCompletion(record)
        CockpitCompletionFeed.shared.didSave()
        CockpitOrchestrationLog.logger.notice("completion recorded for session \(record.id, privacy: .public)")
        return {
            guard await (try? store.completion(id: record.id)) == record else { return }
            try? await store.removeCompletion(id: record.id)
            CockpitCompletionFeed.shared.didSave()
        }
    }
}
