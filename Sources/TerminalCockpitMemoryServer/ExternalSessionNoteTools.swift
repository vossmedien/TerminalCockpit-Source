import CockpitInboxFeature
import Foundation
import ProjectFeature
import SessionInsightFeature

extension DelegationMCPServer {
    func externalNote(_ arguments: [String: Any]) throws -> [String: Any] {
        guard sessionID == nil else { throw ExternalNoteTargetError.helperBoundToTile }
        guard arguments["source_session_id"] == nil else { throw ExternalNoteTargetError.sourceSessionNotExternal }
        let fields = ["request_id", "to", "target_thread_id", "target_project_id", "target_lead_binding_id"]
        for field in fields + ["delegation_id"] where arguments[field] != nil && !(arguments[field] is String) {
            throw ExternalNoteTargetError.fieldNotString(field)
        }
        // An empty address field never reached a target; naming it keeps the address codes exact.
        for field in ["to", "target_thread_id"] where arguments[field] != nil && text(arguments[field]) == nil {
            throw ExternalNoteTargetError.fieldEmpty(field)
        }
        guard let id = text(arguments["request_id"]) else { throw ExternalNoteTargetError.requestIDMissing }
        guard let note = arguments["text"] as? String else { throw ExternalNoteTargetError.textMissing }
        let caller = try storedOrchestratorCaller(arguments)
        let goalCreatedAt = try targetGoalCreatedAt(arguments)
        let address = try externalNoteAddress(arguments)
        let binding = try ExternalSessionNote(
            targetSessionID: address.session, targetThreadID: address.thread, text: note,
            delegationID: text(arguments["delegation_id"]), targetGoalCreatedAt: goalCreatedAt,
            targetProjectID: arguments["target_project_id"] as? String,
            targetLeadBindingID: arguments["target_lead_binding_id"] as? String,
            followsLeadThread: address.followsLead ? true : nil,
        )
        let request = try binding.request(id: id, caller: caller)
        let store = OrchestratorMessageInbox(inbox: inbox)
        let receipt: OrchestratorMessageReceipt
        do {
            let existing = try store.status(id: request.id, caller: caller)
            guard request.isRetry(of: existing.request) else { throw OrchestratorMessageError.conflict }
            receipt = existing
        } catch OrchestratorMessageError.notFound {
            // Information needs only a helper outside every tile; steering keeps the user's setting.
            let snapshot = try requireExternalAgent(caller, arguments: arguments, steering: false)
            _ = try binding.target(
                caller: caller, entries: snapshot.sessions,
                externalDelegation: binding.delegationID.flatMap { inbox.externalReceipt(id: $0) },
            )
            receipt = try store.submit(request)
        }
        return try orchestratorReceipt(receipt)
    }

    /// `to` and `target_thread_id`; a worker of the caller's own delegation by `delegation_id` and
    /// `target_thread_id`, its session from that receipt; or without them the current lead that
    /// `target_project_id` and `target_lead_binding_id` name. `ExternalSessionNote.target` checks
    /// ownership, thread and lead pair either way. Only the lead pair alone lets delivery follow a
    /// later thread change of that lead (`followsLead`); a named thread stays exact.
    private func externalNoteAddress(
        _ arguments: [String: Any],
    ) throws -> (session: String, thread: String, followsLead: Bool) {
        if let session = text(arguments["to"]), let thread = text(arguments["target_thread_id"]) {
            return (session, thread, false)
        }
        if arguments["to"] == nil, let thread = text(arguments["target_thread_id"]),
           let delegation = text(arguments["delegation_id"]) {
            guard let session = inbox.externalReceipt(id: delegation)?.sessionID else {
                throw ExternalNoteTargetError.foreignDelegation
            }
            return (session, thread, false)
        }
        if text(arguments["to"]) != nil {
            throw ExternalNoteTargetError.targetThreadMissing
        }
        if text(arguments["target_thread_id"]) != nil {
            throw ExternalNoteTargetError.targetSessionMissing
        }
        let project = text(arguments["target_project_id"])?.lowercased()
        let lead = text(arguments["target_lead_binding_id"])?.lowercased()
        guard arguments["to"] == nil, arguments["target_thread_id"] == nil, let project, let lead else {
            if arguments["to"] == nil, arguments["target_thread_id"] == nil, (project == nil) != (lead == nil) {
                throw ExternalNoteTargetError.leadBindingIncomplete
            }
            throw ExternalNoteTargetError.targetMissing
        }
        let snapshot = try requireCurrentInsightSnapshot()
        guard let entry = snapshot.sessions.first(where: {
            $0.projectID.lowercased() == project && $0.projectLeadBindingID?.lowercased() == lead
        }) else { throw ExternalNoteTargetError.notCurrentLead }
        guard let thread = entry.nativeThreadID else { throw ExternalNoteTargetError.threadMismatch }
        return (entry.id, thread, true)
    }

    func requireCurrentInsightSnapshot(now: Date = Date()) throws -> SessionInsightSnapshot {
        guard let snapshot = SessionInsightStore(inbox: inbox).read() else {
            throw SessionInsightToolError.cockpitNotRunning
        }
        switch snapshot.freshness(now: now) {
        case .current: return snapshot
        case let .aging(age): throw SessionInsightToolError.cockpitUnresponsive(pid: snapshot.appProcess, age: age)
        case .appGone: throw SessionInsightToolError.cockpitNotRunning
        }
    }

    func requireRunningInsightSnapshot(now: Date = Date()) throws -> SessionInsightSnapshot {
        guard let snapshot = SessionInsightStore(inbox: inbox).read(),
              snapshot.freshness(now: now) != .appGone else {
            throw SessionInsightToolError.cockpitNotRunning
        }
        return snapshot
    }

    func cockpitControlRefusalForMissingDesk(now: Date = Date()) -> SessionControlRefusal {
        guard let snapshot = SessionInsightStore(inbox: inbox).read() else {
            return .cockpitNotRunning
        }
        if case let .aging(age) = snapshot.freshness(now: now) {
            return .cockpitUnresponsive(pid: snapshot.appProcess, age: age)
        }
        return .cockpitNotRunning
    }
}

enum SessionInsightToolError: LocalizedError {
    case cockpitNotRunning
    case cockpitUnresponsive(pid: Int32, age: TimeInterval)

    var errorDescription: String? {
        switch self {
        case .cockpitNotRunning:
            SessionInsightQuery.notRunningCode
                + "Terminal Cockpit läuft nicht oder hat noch keine Sessions veröffentlicht; nichts gesendet."
        case let .cockpitUnresponsive(pid, age):
            SessionInsightQuery.unresponsiveMessage(pid: pid, age: age)
        }
    }
}
