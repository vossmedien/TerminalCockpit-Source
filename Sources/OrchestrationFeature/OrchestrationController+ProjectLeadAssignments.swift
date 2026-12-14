import CoreDomain
import Foundation

public enum ProjectLeadAssignmentStatus: Equatable, Sendable {
    case unassigned
    case dormant(ProjectLeadAssignment)
    case provisioning(ProjectLeadAssignment)
    case bound(ProjectLeadBinding)
    case unresolved
}

public extension OrchestrationController {
    /// One metadata save makes every catalog project addressable without opening a terminal or Goal.
    func ensureProjectLeadAssignments(for projectIDs: [ProjectID]) async throws {
        guard didLoad else { throw ProjectLeadBindingError.updateInProgress }
        let missing = Array(Set(projectIDs)).filter { projectLeadAssignmentStatus(for: $0) == .unassigned }
            .sorted { $0.rawValue.uuidString < $1.rawValue.uuidString }
        guard !missing.isEmpty else { return }
        guard missing.allSatisfy({ !pendingProjectLeadUpdates.contains($0) }) else {
            throw ProjectLeadBindingError.updateInProgress
        }
        pendingProjectLeadUpdates.formUnion(missing)
        defer { pendingProjectLeadUpdates.subtract(missing) }
        let additions = missing.map { ProjectLeadAssignment(projectID: $0) }
        state.settings.projectLeadAssignments = (state.settings.projectLeadAssignments ?? []) + additions
        do {
            try await persist()
            let stored = try await persistence.loadOrchestration().settings.projectLeadAssignments ?? []
            guard additions.allSatisfy({ assignment in
                stored.filter { $0.projectID == assignment.projectID } == [assignment]
            }) else { throw ProjectLeadBindingError.invalid }
        } catch {
            state.settings.projectLeadAssignments?.removeAll { additions.contains($0) }
            throw error
        }
    }

    func projectLeadAssignmentStatus(for projectID: ProjectID) -> ProjectLeadAssignmentStatus {
        guard didLoad, !pendingProjectLeadUpdates.contains(projectID) else { return .unresolved }
        let assignments = assignments(for: projectID)
        let bindings = bindings(for: projectID)
        guard assignments.count <= 1, bindings.count <= 1 else { return .unresolved }
        if let binding = bindings.first {
            return .bound(binding)
        }
        guard let assignment = assignments.first else { return .unassigned }
        return assignment.provisioning == nil ? .dormant(assignment) : .provisioning(assignment)
    }

    /// Metadata only: no selection, evaluation, Goal, PTY or native input.
    func ensureProjectLeadAssignment(for projectID: ProjectID) async throws -> ProjectLeadAssignment {
        guard projectLeadAssignmentStatus(for: projectID) != .unresolved else {
            throw ProjectLeadBindingError.updateInProgress
        }
        if let assignment = assignments(for: projectID).first {
            return assignment
        }
        let assignment = ProjectLeadAssignment(projectID: projectID)
        try await saveAssignment(assignment, replacing: nil, binding: nil)
        return assignment
    }

    /// Only the first concrete request may claim a new original SID. Existing claims are never retried here.
    func claimProjectLeadProvisioning(
        _ assignment: ProjectLeadAssignment, requestID: UUID, authorize: @MainActor () throws -> Void,
    ) async throws -> ProjectLeadAssignment {
        guard projectLeadAssignmentStatus(for: assignment.projectID) == .dormant(assignment) else {
            throw ProjectLeadBindingError.updateInProgress
        }
        try authorize()
        let claimed = ProjectLeadAssignment(
            id: assignment.id, projectID: assignment.projectID,
            provisioning: .init(requestID: requestID, sessionID: assignment.provisioningSessionID),
        )
        try await saveAssignment(claimed, replacing: assignment, binding: nil)
        try requireProjectLeadProvisioning(claimed)
        try authorize()
        return claimed
    }

    /// Synchronous effect fence. The composition root also validates its original launch journal and permits.
    func requireProjectLeadProvisioning(_ assignment: ProjectLeadAssignment) throws {
        guard assignment.provisioning != nil,
              projectLeadAssignmentStatus(for: assignment.projectID) == .provisioning(assignment) else {
            throw ProjectLeadBindingError.invalid
        }
    }

    /// Reconciliation read, not permission to repeat a launch after restart or an uncertain outcome.
    func validatePersistedProjectLeadProvisioning(_ assignment: ProjectLeadAssignment) async throws {
        try requireProjectLeadProvisioning(assignment)
        try await requirePersistedAssignment(assignment, binding: nil, projectID: assignment.projectID)
        try requireProjectLeadProvisioning(assignment)
    }

    /// Retires a provisioning attempt the composition root proved created nothing. The fresh dormant
    /// assignment gets a new ID, so its one later start uses a new intent and reserved SID.
    func releaseUnresolvedProjectLeadProvisioning(_ assignment: ProjectLeadAssignment) async throws {
        try requireProjectLeadProvisioning(assignment)
        try await saveAssignment(
            ProjectLeadAssignment(projectID: assignment.projectID),
            replacing: assignment,
            binding: nil,
        )
    }

    /// Automatic adoption only binds an unbound project; it cannot replace a stopped or changed lead.
    func bindAssignedProjectLead(_ binding: ProjectLeadBinding, assignment: ProjectLeadAssignment) async throws {
        guard binding.projectID == assignment.projectID,
              !binding.threadID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProjectLeadBindingError.invalid
        }
        let status = projectLeadAssignmentStatus(for: assignment.projectID)
        if let provisioning = assignment.provisioning {
            guard status == .provisioning(assignment), binding.sessionID == provisioning.sessionID else {
                throw ProjectLeadBindingError.invalid
            }
        } else {
            guard status == .dormant(assignment) else { throw ProjectLeadBindingError.updateInProgress }
        }
        try await saveAssignment(assignment, replacing: assignment, binding: binding)
    }

    /// Retire an obsolete task-session binding without touching that session or its native Goal.
    /// The composition root must prove that this is not an explicit lead and has no pending input.
    func retireObsoleteProjectLead(
        _ binding: ProjectLeadBinding, authorize: @MainActor () throws -> Void,
    ) async throws {
        let projectID = binding.projectID
        guard didLoad, pendingProjectLeadUpdates.insert(projectID).inserted else {
            throw ProjectLeadBindingError.updateInProgress
        }
        defer { pendingProjectLeadUpdates.remove(projectID) }
        let previous = assignments(for: projectID)
        guard bindings(for: projectID) == [binding], previous.count <= 1 else {
            throw ProjectLeadBindingError.invalid
        }
        try await requirePersistedAssignment(previous.first, binding: binding, projectID: projectID)
        try authorize()
        let next = ProjectLeadAssignment(projectID: projectID)
        state.settings.projectLeads?.removeAll { $0.projectID == projectID }
        replaceAssignment(next, projectID: projectID)
        do {
            try await persist()
            try await requirePersistedAssignment(next, binding: nil, projectID: projectID)
            try requireAssignment(next, bindings: [], projectID: projectID)
        } catch {
            if assignments(for: projectID) == [next], bindings(for: projectID).isEmpty {
                replaceAssignment(previous.first, projectID: projectID)
                state.settings.projectLeads = (state.settings.projectLeads ?? []) + [binding]
            }
            throw error
        }
    }
}

private extension OrchestrationController {
    func assignments(for projectID: ProjectID) -> [ProjectLeadAssignment] {
        (state.settings.projectLeadAssignments ?? []).filter { $0.projectID == projectID }
    }

    func bindings(for projectID: ProjectID) -> [ProjectLeadBinding] {
        (state.settings.projectLeads ?? []).filter { $0.projectID == projectID }
    }

    func saveAssignment(
        _ next: ProjectLeadAssignment, replacing previous: ProjectLeadAssignment?, binding: ProjectLeadBinding?,
    ) async throws {
        let projectID = next.projectID
        guard didLoad, pendingProjectLeadUpdates.insert(projectID).inserted else {
            throw ProjectLeadBindingError.updateInProgress
        }
        defer { pendingProjectLeadUpdates.remove(projectID) }
        let oldBindings = bindings(for: projectID)
        guard oldBindings.count <= 1, binding == nil || oldBindings.isEmpty,
              assignments(for: projectID) == (previous.map { [$0] } ?? []) else {
            throw ProjectLeadBindingError.invalid
        }
        try await requirePersistedAssignment(previous, binding: oldBindings.first, projectID: projectID)
        try requireAssignment(previous, bindings: oldBindings, projectID: projectID)
        replaceAssignment(next, projectID: projectID)
        if let binding {
            state.settings.projectLeads = (state.settings.projectLeads ?? []) + [binding]
        }
        let expectedBindings = binding.map { [$0] } ?? oldBindings
        do {
            try await persist()
            try await requirePersistedAssignment(next, binding: expectedBindings.first, projectID: projectID)
            try requireAssignment(next, bindings: expectedBindings, projectID: projectID)
        } catch {
            // No caller gets an effect grant on failure. A durable/memory mismatch blocks the next claim.
            if assignments(for: projectID) == [next] {
                replaceAssignment(previous, projectID: projectID)
            }
            if let binding, bindings(for: projectID) == [binding] {
                state.settings.projectLeads?.removeAll { $0.projectID == projectID }
            }
            throw error
        }
    }

    func replaceAssignment(_ assignment: ProjectLeadAssignment?, projectID: ProjectID) {
        state.settings.projectLeadAssignments = (state.settings.projectLeadAssignments ?? []).filter {
            $0.projectID != projectID
        } + (assignment.map { [$0] } ?? [])
    }

    func requireAssignment(
        _ assignment: ProjectLeadAssignment?, bindings expected: [ProjectLeadBinding], projectID: ProjectID,
    ) throws {
        guard assignments(for: projectID) == (assignment.map { [$0] } ?? []),
              bindings(for: projectID) == expected else { throw ProjectLeadBindingError.invalid }
    }

    func requirePersistedAssignment(
        _ assignment: ProjectLeadAssignment?, binding: ProjectLeadBinding?, projectID: ProjectID,
    ) async throws {
        let stored = try await persistence.loadOrchestration().settings
        guard (stored.projectLeadAssignments ?? []).filter({ $0.projectID == projectID })
            == (assignment.map { [$0] } ?? []),
            (stored.projectLeads ?? []).filter({ $0.projectID == projectID }) == (binding.map { [$0] } ?? []) else {
            throw ProjectLeadBindingError.invalid
        }
    }
}
