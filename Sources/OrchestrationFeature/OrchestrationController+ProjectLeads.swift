import CoreDomain
import Foundation

public enum ProjectLeadBindingError: Error, LocalizedError {
    case invalid, updateInProgress

    public var errorDescription: String? {
        switch self {
        case .invalid: String(
                localized: "Die Anfrage passt nicht zur aktuellen Bindung des Projekt-Leads (Session, Konto, Thread).",
                bundle: .main,
            )
        case .updateInProgress: String(
                localized: "Die Bindung des Projekt-Leads wird gerade gespeichert; bitte erneut versuchen.",
                bundle: .main,
            )
        }
    }
}

public enum ProjectLeadClosureRole: Equatable, Sendable {
    case nonLead
    case lead(ProjectLeadBinding)
    case unresolved
}

public extension OrchestrationController {
    /// A binding being saved is not yet an input grant. Duplicate project rows fail closed.
    func projectLead(for projectID: ProjectID) -> ProjectLeadBinding? {
        guard !pendingProjectLeadUpdates.contains(projectID) else { return nil }
        let matches = (state.settings.projectLeads ?? []).filter { $0.projectID == projectID }
        return matches.count == 1 ? matches.first : nil
    }

    /// Whether the project has a lead at all. nil while the state is unknown or a binding is being
    /// saved: "unknown" must never read as "no lead".
    func projectLeadPresence(for projectID: ProjectID) -> Bool? {
        guard didLoad, !pendingProjectLeadUpdates.contains(projectID) else { return nil }
        return (state.settings.projectLeads ?? []).contains { $0.projectID == projectID }
    }

    /// A missing chat recipient is not proof that a session has no coordination duty.
    func projectLeadClosureRole(projectID: ProjectID, sessionID: SessionID) -> ProjectLeadClosureRole {
        guard didLoad, !pendingProjectLeadUpdates.contains(projectID) else { return .unresolved }
        let bindings = (state.settings.projectLeads ?? []).filter { $0.projectID == projectID }
        let assignments = (state.settings.projectLeadAssignments ?? []).filter { $0.projectID == projectID }
        guard bindings.count <= 1, assignments.count <= 1 else { return .unresolved }
        if assignments.first?.provisioning?.sessionID == sessionID, bindings.isEmpty {
            return .unresolved
        }
        guard let binding = bindings.first else { return .nonLead }
        return binding.sessionID == sessionID ? .lead(binding) : .nonLead
    }

    /// Uses the existing ordered SQLite/CAS persistence, independently of model evaluation.
    func bindProjectLead(_ binding: ProjectLeadBinding) async throws {
        guard !binding.threadID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProjectLeadBindingError.invalid
        }
        guard pendingProjectLeadUpdates.insert(binding.projectID).inserted else {
            throw ProjectLeadBindingError.updateInProgress
        }
        defer { pendingProjectLeadUpdates.remove(binding.projectID) }
        let old = (state.settings.projectLeads ?? []).filter { $0.projectID == binding.projectID }
        state.settings.projectLeads = (state.settings.projectLeads ?? []).filter {
            $0.projectID != binding.projectID
        } + [binding]
        do { try await persist() }
        catch {
            state.settings.projectLeads = (state.settings.projectLeads ?? []).filter {
                $0.projectID != binding.projectID
            } + old
            throw error
        }
    }
}
