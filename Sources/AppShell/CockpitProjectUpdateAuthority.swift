import CockpitInboxFeature
import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

enum CockpitProjectUpdateAuthority: Sendable {
    struct Session: Equatable, Sendable {
        let id: String
        let projectID: String
        let isLead: Bool

        init(id: String, projectID: String, isLead: Bool = true) {
            self.id = id.lowercased()
            self.projectID = projectID.lowercased()
            self.isLead = isLead
        }
    }

    static func refusal(
        _ request: ProjectUpdateRequest, sessions: [Session], externalControlOn: Bool,
    ) -> String? {
        guard !request.caller.isManaged else {
            guard request.canonicalPath == nil else { return "MANAGED_CANNOT_RELOCATE" }
            let own = sessions.first { $0.id == request.caller.sessionID }
            guard let own, own.projectID == request.projectID else { return "FOREIGN_PROJECT" }
            let boardStart = request.boardStartPaused != nil || request.boardStartRules != nil
            return boardStart && !own.isLead ? "LEAD_ONLY" : nil
        }
        return externalControlOn ? nil : "EXTERNAL_CONTROL_OFF"
    }

    /// The receipt error keeps a stable code; a path or a project name never lands there.
    static func errorCode(_ error: any Error) -> String {
        switch error {
        case ProjectCatalogError.duplicatePath: "DUPLICATE_PATH"
        case ProjectCatalogError.emptyName: "EMPTY_NAME"
        case ProjectCatalogError.notFound: "PROJECT_NOT_FOUND"
        case ProjectCatalogError.notRelocatable: "NOT_RELOCATABLE"
        case ProjectRelocationError.missing: "TARGET_MISSING"
        case ProjectRelocationError.notDirectory: "TARGET_NOT_DIRECTORY"
        case ProjectRelocationError.unreadable: "TARGET_UNREADABLE"
        case ProjectRelocationError.notAFileURL: "TARGET_NOT_A_FILE_URL"
        default: "PROJECT_UPDATE_FAILED"
        }
    }
}
