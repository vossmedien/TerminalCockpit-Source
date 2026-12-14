import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

/// A temporary input hold is not a rejected note. Neither case permits transport bytes.
enum CockpitExternalNoteAdmission: Error, Equatable {
    case waiting(String)
    case rejected(String)

    static func target(
        _ note: ExternalSessionNote, caller: OrchestratorMessageCaller,
        handedOffAccount: String?, sessions: [WorkspaceSession],
    ) throws -> WorkspaceSession {
        guard let target = sessions.first(where: {
            $0.id.rawValue.uuidString.lowercased() == note.targetSessionID
        }) else {
            throw rejected("NOTE_TARGET_SESSION_UNAVAILABLE: Die ursprüngliche Zielsession fehlt.")
        }
        // A note addressed by the lead binding alone names the lead, not the conversation it had at
        // acceptance: it follows a thread change of this same session, and `requireCurrentExternalNoteLead`
        // must then still find this session holding that binding (TC#231). A named thread stays exact.
        guard note.followsLeadThread == true || target.threadID == note.targetThreadID else {
            throw Self.rejected(
                "NOTE_TARGET_THREAD_CHANGED: Der aktuelle Zielthread stimmt nicht mehr mit der Notiz überein.",
            )
        }
        // A managed delegation resolves only a candidate here. The original native launch and
        // exact parent/worker contract must still pass CockpitSessionNoteAuthority before effects.
        // A declared external agent informs any account; its helper proved it runs outside every tile.
        // Its delegation note is bound to its own receipt in `ExternalSessionNote.target`.
        guard (caller.isManaged && note.delegationID != nil) || Self.isExternal(caller)
            || [caller.accountID, handedOffAccount].contains(target.accountID.rawValue.uuidString.lowercased()) else {
            throw Self.rejected(
                "NOTE_TARGET_ACCOUNT_CHANGED: Das aktuelle Zielkonto stimmt nicht mehr mit der Notiz überein.",
            )
        }
        return target
    }

    static func classify(_ error: any Error) -> Self {
        if let admission = error as? Self {
            return admission
        }
        if error is DecodingError {
            return .rejected("NOTE_INVALID_REQUEST")
        }
        // The live workspace already rejected a missing target, thread or lead; a disagreeing
        // published entry is the same transient binding gap the generic refusal had.
        if error is ExternalNoteTargetError {
            return .waiting("NOTE_BINDING_VALIDATION_PENDING")
        }
        switch error as? OrchestratorMessageError {
        case .invalid: return .rejected("NOTE_INVALID_REQUEST")
        case .unavailable: return .waiting("NOTE_BINDING_VALIDATION_PENDING")
        case .busy: return .waiting("NOTE_INBOX_BUSY")
        case .conflict: return .waiting("NOTE_RECEIPT_CHANGED")
        case .notFound: return .rejected("NOTE_RECEIPT_MISSING")
        case nil: return .waiting("NOTE_ADMISSION_RETRY_NEEDED")
        }
    }

    static func isExternal(_ caller: OrchestratorMessageCaller) -> Bool {
        caller.externalAgentID != nil
    }
}

extension CockpitRootView {
    /// Peer discovery exposes only a persisted, currently registered lead, never a role label.
    func currentExternalNoteLeadBindingID(_ session: WorkspaceSession) -> String? {
        guard let orchestration,
              projectController.listedProjects.filter({ $0.id == session.projectID }).count == 1,
              case let .lead(binding) = orchestration.projectLeadClosureRole(
                  projectID: session.projectID, sessionID: session.id,
              ),
              let lead = projectLeadSession(binding), SessionGoalBinding(session).matches(lead),
              session.effectiveHistoryAccountID == lead.effectiveHistoryAccountID else { return nil }
        return binding.id.uuidString.lowercased()
    }

    func requireCurrentExternalNoteLead(_ note: ExternalSessionNote, target: WorkspaceSession) throws {
        guard let binding = note.targetLeadBindingID else { return }
        guard note.targetProjectID == target.projectID.rawValue.uuidString.lowercased() else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_PROJECT_LEAD_BINDING_CHANGED")
        }
        guard currentExternalNoteLeadBindingID(target) == binding else {
            if note.followsLeadThread == true, externalNoteLeadRebindPending(binding, target: target) {
                throw CockpitExternalNoteAdmission.waiting("NOTE_LEAD_REBIND_PENDING")
            }
            throw CockpitExternalNoteAdmission.rejected("NOTE_PROJECT_LEAD_BINDING_CHANGED")
        }
    }

    /// The tile already runs its new conversation while the binding still names the old one: the
    /// runtime switch rebinds only after its commit (`rebindHandedOffProjectLead`), and a binding
    /// update in flight resolves nothing. The same binding on this same session is waited for, never
    /// delivered early; the note's delivery window still bounds the wait (TC#231).
    private func externalNoteLeadRebindPending(_ binding: String, target: WorkspaceSession) -> Bool {
        guard let orchestration,
              projectController.listedProjects.filter({ $0.id == target.projectID }).count == 1 else { return false }
        switch orchestration.projectLeadClosureRole(projectID: target.projectID, sessionID: target.id) {
        case .unresolved: return true
        case let .lead(lead):
            return lead.id.uuidString.lowercased() == binding && lead.sessionID == target.id
                && projectLeadSession(lead) == nil
        default: return false
        }
    }
}
