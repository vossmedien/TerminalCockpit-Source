import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionInsightFeature

public extension ExternalSessionNote {
    /// Accepts UUIDs (Codex/Claude) as well as provider-native session/thread IDs (OpenCode `ses_…`,
    /// Antigravity conversation IDs) while rejecting whitespace and control characters.
    static func isValidProviderThreadID(_ value: String) -> Bool {
        if UUID(uuidString: value) != nil {
            return true
        }
        guard value.count >= 4, value.count <= 128 else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57)
                || byte == 46 || byte == 95 || byte == 45 || byte == 58
        }
    }

    /// A managed caller reaches only its exact delegation partner. A declared external agent may
    /// inform any open session regardless of account or repository: notes stay information, never
    /// steering, and its helper must prove it runs outside every tile (`SessionControlAuthority`).
    /// Naming a delegation, it must be the agent's own: `externalDelegation` is that receipt.
    func target(
        caller: OrchestratorMessageCaller, entries: [SessionInsightEntry],
        delegation: SessionNoteDelegationBinding? = nil, externalDelegation: ExternalDelegationReceipt? = nil,
    ) throws -> SessionInsightEntry {
        guard (targetProjectID == nil) == (targetLeadBindingID == nil),
              targetProjectID == nil || (!caller.isManaged && delegationID == nil && targetGoalCreatedAt == nil)
        else { throw OrchestratorMessageError.unavailable }
        if let delegationID, !caller.isManaged {
            guard let receipt = externalDelegation, receipt.id == delegationID,
                  receipt.externalAgentID.lowercased() == caller.externalAgentID,
                  receipt.sessionID?.lowercased() == targetSessionID else {
                throw ExternalNoteTargetError.foreignDelegation
            }
            let target = try externalTarget(entries: entries)
            // The receipt names the launch conversation; a switch on the same tile keeps the delegation.
            guard receipt.threadID.map({ target.continues(threadID: $0, accountID: receipt.accountID) }) != false
            else { throw ExternalNoteTargetError.foreignDelegation }
            return target
        }
        if let delegationID {
            guard caller.isManaged, let delegation, delegation.delegationID == delegationID,
                  delegation.target.id.lowercased() == targetSessionID,
                  delegation.target.nativeThreadID == targetThreadID,
                  delegation.confirms(caller: caller, entries: entries) else {
                throw OrchestratorMessageError.unavailable
            }
            return delegation.target
        }
        guard !caller.isManaged else { throw OrchestratorMessageError.unavailable }
        return try externalTarget(entries: entries)
    }

    /// Each refusal names what the declared external agent must correct; none grants a new right.
    private func externalTarget(entries: [SessionInsightEntry]) throws -> SessionInsightEntry {
        guard let target = entries.first(where: { $0.id.lowercased() == targetSessionID }) else {
            throw ExternalNoteTargetError.unknownTarget
        }
        // A note addressed by the lead binding alone follows a thread change of this same session;
        // the binding check below decides. A named thread stays exact.
        let followsLead = followsLeadThread == true && target.nativeThreadID != nil
        guard followsLead || target.nativeThreadID == targetThreadID else {
            throw ExternalNoteTargetError.threadMismatch
        }
        guard target.accountID != nil else { throw ExternalNoteTargetError.targetAccountUnbound }
        // An explicit lead port must still name the currently registered lead of that project.
        if let targetProjectID, let targetLeadBindingID {
            guard target.projectID.lowercased() == targetProjectID,
                  target.projectLeadBindingID?.lowercased() == targetLeadBindingID else {
                throw ExternalNoteTargetError.notCurrentLead
            }
        }
        return target
    }
}

/// Why a declared external note was refused before or at target resolution. Each code names the
/// missing condition; none grants a new right.
public enum ExternalNoteTargetError: LocalizedError, Equatable, Sendable {
    case unknownTarget, threadMismatch, targetAccountUnbound, notCurrentLead, foreignDelegation
    case helperBoundToTile, sourceSessionNotExternal, fieldNotString(String), fieldEmpty(String), requestIDMissing,
         textMissing
    case targetThreadMissing, targetSessionMissing, leadBindingIncomplete, targetMissing

    public var errorDescription: String? {
        switch self {
        case .helperBoundToTile:
            "NOTE_HELPER_BOUND_TO_TILE: Dieser Helper gehört zu einer Cockpit-Kachel; external_agent_id gilt nur "
                + "für Helper außerhalb jeder Kachel. Aus der Kachel ohne external_agent_id senden. Nichts gesendet."
        case .sourceSessionNotExternal:
            "NOTE_SOURCE_SESSION_NOT_EXTERNAL: source_session_id gibt es nur für verwaltete Sessions; mit "
                + "external_agent_id weglassen. Nichts gesendet."
        case let .fieldNotString(field):
            "NOTE_FIELD_NOT_STRING: \(field) muss ein String sein. Nichts gesendet."
        case let .fieldEmpty(field):
            "NOTE_FIELD_EMPTY: \(field) ist leer; weglassen oder den Wert aus cockpit_sessions setzen. Nichts gesendet."
        case .requestIDMissing:
            "NOTE_REQUEST_ID_MISSING: request_id (neue UUID, bei Wiederholung unverändert) fehlt. Nichts gesendet."
        case .textMissing:
            "NOTE_TEXT_MISSING: text fehlt oder ist kein String. Nichts gesendet."
        case .targetThreadMissing:
            "NOTE_TARGET_THREAD_MISSING: Zu „to“ fehlt target_thread_id (source_thread_id der Zielsession aus "
                + "cockpit_sessions). Nichts gesendet."
        case .targetSessionMissing:
            "NOTE_TARGET_SESSION_MISSING: Zu target_thread_id fehlt „to“ (volle Session-ID) oder die eigene "
                + "delegation_id. Nichts gesendet."
        case .leadBindingIncomplete:
            "NOTE_LEAD_BINDING_INCOMPLETE: target_project_id und target_lead_binding_id nur zusammen angeben. "
                + "Nichts gesendet."
        case .targetMissing:
            "NOTE_TARGET_MISSING: Ziel fehlt: „to“ und target_thread_id, target_thread_id und delegation_id oder "
                + "target_project_id und target_lead_binding_id. Nichts gesendet."
        case .unknownTarget:
            "NOTE_TARGET_UNKNOWN: Keine offene Session mit dieser ID („to“). cockpit_sessions mit scope "
                + "„all“ nennt source_session_id und source_thread_id; nichts gesendet."
        case .threadMismatch:
            "NOTE_TARGET_THREAD_MISMATCH: target_thread_id ist nicht der aktuelle native Thread der Zielsession; "
                + "den aktuellen source_thread_id-Wert aus cockpit_sessions übernehmen. Nichts gesendet."
        case .targetAccountUnbound:
            "NOTE_TARGET_ACCOUNT_UNBOUND: Die Zielsession hat noch kein gebundenes Konto; später mit neuer "
                + "request_id erneut senden. Nichts gesendet."
        case .notCurrentLead:
            "NOTE_TARGET_NOT_CURRENT_LEAD: target_project_id und target_lead_binding_id nennen nicht den aktuellen "
                + "Lead dieser Session; die Werte aus cockpit_sessions übernehmen. Nichts gesendet."
        case .foreignDelegation:
            "NOTE_DELEGATION_FOREIGN: delegation_id ist keine eigene Delegation dieser external_agent_id oder "
                + "„to“ ist nicht ihr Worker; cockpit_delegation_status nennt Session und Thread. Nichts gesendet."
        }
    }
}
