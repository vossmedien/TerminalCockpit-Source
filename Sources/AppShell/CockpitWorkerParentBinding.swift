import CoreDomain
import OrchestrationFeature
import PersistenceAPI

extension CockpitRootView {
    /// A source tile may name the request, but it cannot become the worker's parent across projects.
    static func workerParentProjectMatches(_ parentProjectID: ProjectID?, projectID: ProjectID) -> Bool {
        parentProjectID == nil || parentProjectID == projectID
    }

    static func requireMatchingParentProject(_ parent: WorkspaceSession?, project: PersistedProject) throws {
        guard workerParentProjectMatches(parent?.projectID, projectID: project.id) else {
            throw NativeControlError(
                "Die Ursprungskachel gehört zu einem anderen Projekt; "
                    + "nenne die Parent-Kachel des Zielprojekts explizit.",
            )
        }
    }

    static func requiredHandoffID(_ action: OrchestratorAction, delegationID: String?) throws -> String {
        guard let id = delegationID ?? action.handoffID ?? action.workDraft?.workPackageID.rawValue.uuidString else {
            throw NativeControlError(
                "Neue Worker brauchen eine stabile handoff_id; bei Wiederholung dieselbe ID verwenden.",
            )
        }
        return id
    }
}
