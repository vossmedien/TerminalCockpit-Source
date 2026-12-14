import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitRootView {
    func noteHeldLeadHandback(
        _ record: NativeInstructionRecord, error: any Error,
        gate: (key: LeadHandbackRetryBackoff.Key, fingerprint: String)?,
    ) {
        let session = record.receipt.target.sessionID
        let reason = "Lead-Abnahme behält Originalreport: \(type(of: error)); "
            + "Owner Projektlead, Originalbindung prüfen."
        guard let gate else { return NativeInputHolds.note(session, reason) }
        guard LeadHandbackRetries.state.recordFailure(
            gate.key, reason: String(describing: error), fingerprint: gate.fingerprint, now: .now,
        ) else { return }
        let line = "native input held session=\(session.rawValue.uuidString): \(reason) Nächster Versuch in "
            + "\(Int(LeadHandbackRetryBackoff.base)) s, danach wachsend bis \(Int(LeadHandbackRetryBackoff.cap)) s."
        CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
    }

    func workerReportMessage(
        _ report: DelegationReport, worker: SessionID, link: WorkerLink,
    ) async -> String {
        let evidence = if let worktree = link.worktree {
            await GitParallelWork.evidence(in: URL(fileURLWithPath: worktree), executor: CockpitGitWorkspace.executor)
        } else {
            BranchEvidence?.none
        }
        return await WorkerResultMessage.render(
            delegationID: report.delegationID, provider: link.provider, outcome: report.outcome ?? .success,
            summary: report.summary, path: report.path ?? Self.place(of: link), nextStep: report.nextStep,
            cost: workerCostLine(worker, link: link),
        ) + WorkerChecklistText.resultLine(SessionChecklistMonitor.shared.lists[worker]) + WorkerEvidence.text(evidence)
            + Self.textReportPrecheck(report, link: link, evidence: evidence)
    }

    /// A Codex worker's precheck travels with its lead acceptance; a text-only report carries the same
    /// non-blocking block.
    private static func textReportPrecheck(
        _ report: DelegationReport, link: WorkerLink, evidence: BranchEvidence?,
    ) async -> String {
        guard link.reportsAsText, evidence != nil, let worktree = link.worktree, let contract = link.contract,
              let head = try? await GitWorkspaceService(executor: CockpitGitWorkspace.executor)
              .inspect(URL(fileURLWithPath: worktree)).head
        else { return "" }
        let precheck = await reportPrecheck(report, contract, worktree, head)
        return "\n\n" + precheckText(precheck, seed: "precheck:\(report.delegationID):\(head)")
    }

    static func externalReportMatches(
        _ report: DelegationReport, receipt: ExternalDelegationReceipt?,
    ) -> Bool {
        guard let receipt, receipt.id == report.delegationID, receipt.state == .reported,
              let recorded = receipt.report else { return false }
        return recorded.outcome == (report.outcome ?? .success).rawValue
            && recorded.summary == ExternalDelegationReceipt.redactedSummary(report.summary)
            && recorded.path == report.path
            && recorded.nextStep == report.nextStep.map(ExternalDelegationReceipt.redactedSummary)
    }
}
