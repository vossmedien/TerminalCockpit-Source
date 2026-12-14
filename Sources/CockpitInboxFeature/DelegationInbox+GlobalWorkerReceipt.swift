import Foundation

/// A worker the Cockpit started without a parent session (the coordinator's start for an external
/// orchestrator task) names a `delegation_id` in its brief like any delegated worker. Without a
/// receipt its `cockpit_report` was refused as foreign (TC-SENDER-FOREIGN-01, LUVO-DIM-01): the
/// sender check accepts only the session a receipt names (ADR 0045). The start writes that receipt.
public extension DelegationInbox {
    /// Writes a `started` session receipt naming `sessionID` as the worker. An existing receipt of
    /// this ID (an external agent's or a session's delegation) stays exactly as it is: the binding is
    /// added, never moved to another session.
    @discardableResult
    func bindGlobalWorker(
        id: String, sessionID: String, projectID: String?, workingDirectory: String, provider: String?,
        goal: String?, now: Date = Date(),
    ) throws -> Bool {
        guard !sessionID.isEmpty, isExternalReceiptMissing(id: id) else { return false }
        let request = DelegationRequest(
            id: id, task: goal ?? "", provider: provider, reason: nil, workingDirectory: workingDirectory,
            processAncestors: [], sessionID: nil, createdAt: now,
        )
        var receipt = ExternalDelegationReceipt(request: request, state: .started, now: now)
        receipt.sessionID = sessionID
        receipt.projectID = projectID
        receipt.goal = goal
        try save(receipt)
        return true
    }
}
