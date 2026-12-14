import Foundation

public enum SessionProjectMoveOrchestration {
    /// Keep task/history identities and accounting. The destination stays unconnected until an
    /// explicit original-session restore binds its actual backend; moving does not dispatch work.
    public static func applying(_ request: SessionProjectMoveRequest, to state: OrchestrationState) throws
        -> OrchestrationState {
        try request.validate()
        let id = request.source.sessionID
        guard !(state.settings.projectLeads ?? []).contains(where: { $0.sessionID == id }),
              !(state.settings.projectLeadAssignments ?? []).contains(where: { $0.provisioning?.sessionID == id }),
              !state.journal.contains(where: { $0.target.sessionID == id && !$0.deliveryState.isResolved }),
              !state.workPackages.contains(where: { $0.owner.sessionID == id && $0.activeExecutionThreadID != nil })
        else { throw SessionProjectMoveError.routingOwned }
        var next = state
        next.settings.selectedSessions = try state.settings.selectedSessions.map { try moved($0, using: request) }
        for index in next.tasks.indices {
            if let responsible = next.tasks[index].responsibleSession, responsible.sessionID == id {
                next.tasks[index].responsibleSession = try moved(responsible, using: request)
                if !next.tasks[index].projectReferences.contains(request.destination.workingDirectory) {
                    next.tasks[index].projectReferences.append(request.destination.workingDirectory)
                }
                next.tasks[index].snapshot.isFresh = false
            }
            next.tasks[index].involvedSessions = try next.tasks[index].involvedSessions.map {
                try moved($0, using: request)
            }
        }
        for index in next.workPackages.indices {
            next.workPackages[index].owner = try moved(next.workPackages[index].owner, using: request)
        }
        let (revision, overflow) = state.revision.addingReportingOverflow(1)
        guard !overflow else { throw SessionProjectMoveError.persistenceFailed }
        next.revision = revision
        return next
    }

    private static func moved(_ identity: OrchestrationSessionIdentity, using request: SessionProjectMoveRequest)
        throws -> OrchestrationSessionIdentity {
        guard identity.sessionID == request.source.sessionID else { return identity }
        // Historical involvement can contain this session's older provider/account generations.
        // Preserve those; only the exact current original thread changes its project binding.
        guard identity.accountID == request.source.runtime.accountID,
              identity.threadID == request.source.threadID else { return identity }
        guard identity.projectID == request.source.projectID else { throw SessionProjectMoveError.sourceChanged }
        return .init(
            accountID: identity.accountID, projectID: request.destination.projectID,
            sessionID: identity.sessionID, threadID: identity.threadID, runtimeIdentifier: "unconnected",
        )
    }
}
