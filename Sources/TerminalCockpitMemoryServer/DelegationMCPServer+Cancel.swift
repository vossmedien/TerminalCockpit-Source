import CockpitInboxFeature
import Foundation
import GitWorkspaceAdapter
import SessionInsightFeature

/// #348: `cockpit_delegate_cancel` lets the owner of a delegation take it back while it has not started
/// (`received` or `approved`). Like `cockpit_delegate` and `cockpit_report`, the helper writes the receipt itself,
/// under the report writer lock (`DelegationInbox.withdraw`): the end is durable and answered at once, and no
/// start path takes a `declined` receipt. File claims and the ticket binding are the app's; it frees them from
/// the receipt's `withdrawnAt` (`Sources/AppShell/CockpitDelegationWithdrawal.swift`).
extension DelegationMCPServer {
    func delegateCancelResult(_ arguments: [String: Any]) throws -> [String: Any] {
        guard let id = nonEmpty(arguments["delegation_id"])?.lowercased(), ExternalDelegationReceipt.isValidID(id)
        else { throw DelegationToolError.missing("delegation_id") }
        guard let reason = arguments["reason"] as? String, DelegationInbox.validWithdrawReason(reason) != nil else {
            throw DelegationWithdrawError.invalidReason
        }
        // Only the owning tile itself; an external agent never withdraws a tile's order.
        guard case let .managedSelf(session) = try controlAuthority(arguments) else {
            throw DelegationWithdrawError.foreign(id)
        }
        if let proof = try supersededProof(arguments, delegation: id) {
            return try supersededResult(id: id, reason: reason, proof: proof, session: session)
        }
        let withdrawal = try inbox.withdraw(id: id, reason: reason, requesterSessionID: session)
        let text = (withdrawal.alreadyWithdrawn ? "bereits zurückgezogen" : "zurückgezogen")
            + ": Delegation \(id), vorher \(withdrawal.previousState.rawValue), Grund: \(withdrawal.reason). "
            + "Der Auftrag startet nicht mehr; Dateiansprüche und Ticketbindung gibt die App binnen etwa einer "
            + "Minute frei."
        var result = MCPStdio.text(text)
        result["structuredContent"] = [
            "delegation_id": id, "previous_state": withdrawal.previousState.rawValue,
            "state": withdrawal.receipt.state.rawValue, "reason": withdrawal.reason,
            "withdrawn_at": withdrawal.receipt.withdrawnAt?.formatted(.iso8601) ?? "",
            "already_withdrawn": withdrawal.alreadyWithdrawn,
        ]
        return result
    }
}

/// TC#400 case B: `superseded_commit` (an ancestor of the integration target, checked here with Git read
/// commands) or `superseded_ticket` (a GitHub link) ends an open or reported delegation whose content is done
/// on the default branch another way.
extension DelegationMCPServer {
    /// The checked proof, nil without either argument; a given but unproven one refuses.
    func supersededProof(_ arguments: [String: Any], delegation id: String) throws -> String? {
        let commit = nonEmpty(arguments["superseded_commit"])?.lowercased()
        let ticket = nonEmpty(arguments["superseded_ticket"])
        guard commit != nil || ticket != nil else { return nil }
        if let ticket {
            guard let link = DelegationInbox.ticketLink(ticket) else {
                throw DelegationWithdrawError.unproven("superseded_ticket ist kein GitHub-Issue-/PR-Link")
            }
            return "Ticket " + link
        }
        guard let commit else { return nil }
        let folders = [inbox.externalReceipt(id: id)?.workingDirectory, nonEmpty(arguments["cwd"])]
            .compactMap(\.self).map { URL(fileURLWithPath: $0) }
        let check = try ReleaseAsync.wait {
            await IntegratedRevision.check(commit, in: folders, executor: GitProcessExecutor())
        }
        guard let proof = check.proof else { throw DelegationWithdrawError.unproven(check.refusal ?? "") }
        return "Commit \(commit.prefix(12)) ist Vorfahre von \(proof)"
    }

    func supersededResult(id: String, reason: String, proof: String, session: String) throws -> [String: Any] {
        let lead = SessionInsightStore(inbox: inbox).read()?.sessions
            .first { $0.id.lowercased() == session.lowercased() && $0.projectLeadBindingID != nil }?.projectID
        let ended = try inbox.endSuperseded(
            id: id, reason: reason, proof: proof, caller: session, leadProject: lead,
        )
        let text = (ended.alreadyWithdrawn ? "bereits beendet" : "superseded")
            + ": Delegation \(id), vorher \(ended.previousState.rawValue), Beleg: \(proof). Dateiansprüche und "
            + "Ticketbindung gibt die App binnen etwa einer Minute frei; eine noch laufende Worker-Kachel per "
            + "cockpit_session_stop beenden."
        var result = MCPStdio.text(text)
        result["structuredContent"] = [
            "delegation_id": id, "previous_state": ended.previousState.rawValue, "state": ended.receipt.state.rawValue,
            "superseded_proof": ended.receipt.supersededProof ?? proof, "already_withdrawn": ended.alreadyWithdrawn,
        ]
        return result
    }
}

enum DelegateCancelToolDefinitions {
    static let name = "cockpit_delegate_cancel"

    /// ADR 0071 §3: kept short; the refusals name the states and the Stopp path.
    static var tool: [String: Any] {
        [
            "name": name,
            "description": "Zieht eigene Delegation in received/approved zurück (nicht gestartet); mit Quittung. "
                + "Ab started: Stopp. Schon auf main erledigt: superseded_commit/_ticket beendet auch "
                + "laufende/gemeldete.",
            "inputSchema": DelegationToolDefinitions.schema(properties: [
                "delegation_id": ["type": "string"],
                "reason": ["type": "string", "minLength": 1, "maxLength": DelegationInbox.maxWithdrawReasonLength],
                "superseded_commit": ["type": "string", "pattern": "^[0-9a-fA-F]{7,40}$"],
                "superseded_ticket": ["type": "string", "maxLength": 200],
                "cwd": ["type": "string"],
            ], required: ["delegation_id", "reason", "cwd"]),
        ]
    }
}
