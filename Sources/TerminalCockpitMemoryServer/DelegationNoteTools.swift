import CockpitInboxFeature
import Foundation
import SessionInsightFeature

/// Delegation-bound `cockpit_note` routing and error reporting (TC#293):
/// - A worker calling with its own `delegation_id` and no `to` addresses its recorded parent (lead).
/// - Parent → worker calls (`linkedNote`) list every missing or forbidden field explicitly instead of
///   an opaque `INVALID_ARGUMENT: delegation_note`.
extension DelegationMCPServer {
    struct LinkedNoteFields {
        let id: String
        let target: String
        let thread: String
        let note: String
        let delegation: String
    }

    func workerNoteToParent(_ arguments: [String: Any]) throws -> String? {
        guard text(arguments["to"]) == nil, text(arguments["target_thread_id"]) == nil,
              arguments["target_goal_created_at"] == nil, arguments["resume_original_goal"] == nil,
              let delegation = text(arguments["delegation_id"]) else { return nil }
        let snapshot = try requireRunningInsightSnapshot()
        let caller = SessionInsightCaller.resolve(hints(arguments), in: snapshot.sessions)
        guard let caller, caller.mayWrite,
              caller.entry.workerDelegationID?.lowercased() == delegation.lowercased() else { return nil }
        guard let parentID = caller.entry.workerParentSessionID,
              snapshot.sessions.contains(where: { $0.id.lowercased() == parentID.lowercased() }) else {
            throw DelegationNoteError.parentUnavailable(delegation)
        }
        return try note(arguments, resolvedTarget: parentID)
    }

    func forbiddenDelegationFields(_ arguments: [String: Any]) -> [String]? {
        let forbidden = ["external_agent_id", "target_project_id", "target_lead_binding_id"]
            .filter { arguments[$0] != nil }
        return forbidden.isEmpty ? nil : forbidden
    }

    func linkedNoteFields(_ arguments: [String: Any]) throws -> LinkedNoteFields {
        if let forbidden = forbiddenDelegationFields(arguments) {
            throw DelegationNoteError.forbiddenFields(forbidden)
        }
        let required = [
            "request_id", "to", "target_thread_id", "source_session_id", "source_thread_id",
            "delegation_id", "text", "cwd",
        ]
        let missing = required.filter { text(arguments[$0]) == nil }
        guard missing.isEmpty,
              let id = text(arguments["request_id"]), let target = text(arguments["to"]),
              let thread = text(arguments["target_thread_id"]), let note = arguments["text"] as? String,
              let delegation = text(arguments["delegation_id"]) else {
            throw DelegationNoteError.missingFields(missing)
        }
        return LinkedNoteFields(id: id, target: target, thread: thread, note: note, delegation: delegation)
    }
}

enum DelegationNoteError: LocalizedError, Equatable {
    case missingFields([String])
    case forbiddenFields([String])
    case parentUnavailable(String)

    var errorDescription: String? {
        switch self {
        case let .missingFields(fields):
            "NOTE_DELEGATION_FIELDS_MISSING: \(fields.joined(separator: ", ")). "
                + "Elternsession → Worker braucht request_id, to, target_thread_id, source_session_id, "
                + "source_thread_id, delegation_id, text und cwd. "
                + "Worker → Lead: eigene delegation_id ohne „to“ (delegation_id, text, cwd) "
                + "oder ohne delegation_id mit „to“ = Lead-Session-ID und cwd."
        case let .forbiddenFields(fields):
            "NOTE_DELEGATION_FIELDS_FORBIDDEN: \(fields.joined(separator: ", ")). "
                + "Diese Felder sind zusammen mit delegation_id auf einer verwalteten Session nicht zulässig; "
                + "für Delegationsnotizen weglassen."
        case let .parentUnavailable(delegation):
            "NOTE_DELEGATION_PARENT_UNAVAILABLE: Elternsession (Lead) zu delegation_id „\(delegation)“ "
                + "ist im Cockpit nicht offen oder nicht im WorkerLink hinterlegt. "
                + "Rufe cockpit_sessions auf und sende ohne delegation_id mit „to“ = Lead-Session-ID und cwd."
        }
    }
}
