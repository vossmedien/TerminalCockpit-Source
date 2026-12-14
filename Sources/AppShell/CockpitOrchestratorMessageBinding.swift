import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

extension CockpitRootView {
    func messageSourcePath(_ request: OrchestratorMessageRequest) -> String? {
        workspaceSessions.first { $0.id.rawValue.uuidString.lowercased() == request.caller.sessionID }?.path
    }

    func messageBindingIsCurrent(
        _ request: OrchestratorMessageRequest, sourcePath: String?, account: AccountID, thread: String,
        controller: OrchestrationController, acceptsChangedCoordinatorThread: Bool = false,
    ) -> Bool {
        guard controller.state.settings.enabled, controller.workAllowed(),
              controller.state.settings.orchestratorAccountID == account else { return false }
        guard acceptsChangedCoordinatorThread || controller.coordinatorMessageThread == thread else {
            return false
        }
        guard request.caller.isManaged else { return true }
        guard let sourcePath,
              let source = workspaceSessions.first(where: {
                  $0.id.rawValue.uuidString.lowercased() == request.caller.sessionID
              }) else { return false }
        return Self.managedMessageSourceMatches(
            request, source: source, sourcePath: sourcePath,
        )
    }

    /// An owner can report why a stopped scope remains stopped. The report is read-only and may
    /// reach the coordinator, but a stopped source can never schedule task assessment from it.
    static func managedMessageSourceMatches(
        _ request: OrchestratorMessageRequest, source: WorkspaceSession, sourcePath: String,
    ) -> Bool {
        let directory = URL(fileURLWithPath: source.path).standardizedFileURL.resolvingSymlinksInPath()
        return source.path == sourcePath && directory.path == request.caller.cwd
            && source.threadID == request.caller.threadID
            && source.accountID.rawValue.uuidString.lowercased() == request.caller.accountID
    }

    static func mayScheduleManagedInformationAssessment(sourceIsRunning: Bool) -> Bool {
        sourceIsRunning
    }
}
