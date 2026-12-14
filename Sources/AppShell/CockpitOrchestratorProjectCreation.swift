import CoreDomain
import Foundation
import MacIntegration
import OrchestrationFeature
import ProjectFeature

extension CockpitRootView {
    /// Creates or registers one folder, but intentionally never starts a worker as a side effect.
    func createProjectForCoordinator(
        _ action: OrchestratorAction,
        context: ActionContext,
        execution: CockpitCompanionExecution? = nil,
    ) async throws -> (text: String, projectID: ProjectID) {
        try execution?.require()
        try CockpitScheduledOrchestratorExecution.requireProject(nil, run: context.scheduledRun)
        guard context.origin == nil || context.userDirected else {
            throw NativeControlError("Projekte legt der Orchestrator nur auf ausdrücklichen Nutzerwunsch an.")
        }
        guard let path = action.path else { throw NativeControlError("Der relative Projektpfad fehlt.") }
        let target = OrchestratorRouting.Target(
            names: [path, (path as NSString).lastPathComponent],
            isOriginOrLinked: false,
        )
        guard OrchestratorRouting.allows(target, request: context.request)
            || OrchestratorProjectNamingAuthorization.allowsNewName(
                request: context.request, registeringExisting: action.registerExisting == true,
            ) else {
            throw NativeControlError("Bitte den gewünschten Projektordner im Auftrag ausdrücklich benennen.")
        }
        guard let permit = CockpitGlobalStopPolicy.shared.workPermit() else {
            throw NativeControlError("Alle Aktionen sind gestoppt; nichts ausgeführt.")
        }
        let sourceAuthorization = execution?.authorizeStorage
        let stopAuthorization = scheduledProjectStorageAuthorization(context.scheduledRun, permit: permit)
        let authorizeStorage: @Sendable () throws -> Void = {
            try sourceAuthorization?()
            try stopAuthorization()
        }
        let directory = try await CanonicalProjectDirectoryCreator().create(
            .init(relativePath: path, registerExisting: action.registerExisting == true),
            authorize: authorizeStorage, authorizeAsync: context.authorizeEffect,
        )
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        try execution?.require()
        let project = try await projectController.registerOrchestratorProject(
            at: directory.directoryURL, authorize: authorizeStorage, authorizeAsync: context.authorizeEffect,
        )
        let verb = directory.wasCreated ? "angelegt und registriert" : "registriert"
        return (
            "Projekt \(verb): \(project.name) (ID \(project.id.rawValue.uuidString), Pfad \(project.canonicalPath)).",
            project.id,
        )
    }
}
