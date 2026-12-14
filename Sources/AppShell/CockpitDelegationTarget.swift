import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature

/// Where a session's delegated worker runs. A worker reports to its requester, and a worker's parent
/// must belong to the worker's own project (`requireMatchingParentProject`). A `target_project` of
/// another project cannot bypass that boundary. Resolve registered worktrees before comparing project
/// identity; genuine foreign work needs the existing lead/coordinator handoff, not a new user start.
extension CockpitRootView {
    func refusesForeignTarget(_ request: DelegationRequest, requester: WorkspaceSession) -> Bool {
        guard let target = request.targetProject else { return false }
        guard let project = Self.resolveDelegationProject(target, in: projectController.listedProjects) else {
            var unplaced = OrchestratorAction(kind: .startSession)
            return !placeDelegation(&unplaced, request: request, requester: requester)
        }
        guard !Self.workerParentProjectMatches(requester.projectID, projectID: project.id) else { return false }
        declineDelegation(
            request.id, requester: requester.id,
            reason: Self.foreignTargetReason(target: project.name, own: requester.project),
        )
        return true
    }

    static func foreignTargetReason(target: String, own: String) -> String {
        String(
            localized: """
            target_project \(target) ist nicht das Projekt deiner Kachel (\(own)); ein Worker berichtet nur an \
            eine Kachel seines eigenen Projekts. Für Arbeit in deinem Projekt lass target_project weg. Für \
            bereits bewilligte Arbeit in \(target) nutze den bestehenden Lead-/Orchestrator-Handoff: Melde \
            Originaldispatch, Quell-/Zielprojekt und vollständigen Vertrag höchstens einmal mit \
            cockpit_orchestrator_message, damit der zuständige Projekt-Lead seine eigenen Worker beauftragt \
            und den Handback zurückführt. Vorhandene Nutzerfreigaben bleiben gültig; fehlende Freigaben \
            ersetzt diese Meldung nicht. Prüfe einen vorhandenen Übergabebeleg; sending oder unknown \
            niemals erneut senden. Ein neuer Nutzerstart im Zielprojekt ist keine pauschale Voraussetzung.
            """,
            bundle: .main,
        )
    }

    /// An explicit registered target project wins and an unknown folder never falls back to another
    /// one; otherwise a chat's helper works in the chat's folder without git or project (ADR 0026).
    func placeDelegation(
        _ action: inout OrchestratorAction, request: DelegationRequest, requester: WorkspaceSession,
    ) -> Bool {
        guard let target = request.targetProject else {
            (action.worktree, action.project) = isChatSession(requester.id) ? (false, nil) : (true, action.project)
            return true
        }
        guard let project = Self.resolveDelegationProject(target, in: projectController.listedProjects) else {
            declineDelegation(
                request.id,
                requester: requester.id,
                reason: String(localized: "Zielprojekt \(target) ist nicht registriert.", bundle: .main),
            )
            return false
        }
        (action.worktree, action.project) = (true, project.canonicalPath)
        return true
    }
}
