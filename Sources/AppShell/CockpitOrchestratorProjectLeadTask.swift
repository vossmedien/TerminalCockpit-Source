import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI

extension CockpitRootView {
    func performProjectOrChatAction(
        _ action: OrchestratorAction, context: inout ActionContext, permit: CockpitGlobalStopPermit,
    ) async throws -> String {
        switch action.kind {
        case .createProject:
            let created = try await createProjectForCoordinator(action, context: context)
            context.createdProjects.insert(created.projectID)
            return created.text
        case .projectTask:
            if action.projects?.isEmpty == false {
                return try await beginProjectLeadCampaign(action, context: &context)
            }
            return try await forwardProjectTaskToLead(action, context: &context)
        case .startChat:
            return try await startChatForCoordinator(action, context: context)
        case .startSession:
            if Self.startsChat(action, projects: projectController.listedProjects)
                || startsChat(fromChat: action, origin: context.origin) {
                return try await startChatForCoordinator(action, context: context)
            }
            if shouldForwardProjectSessionStartToLead(context: context) {
                return try await forwardProjectTaskToLead(action, context: &context)
            }
            let id = try await startWorker(action, origin: context.origin, routing: context, launchPermit: permit)
            return "Session gestartet: \(id.rawValue.uuidString)."
        default:
            throw NativeControlError("Keine Projekt- oder Chataction.")
        }
    }

    /// A direct project request belongs to its enduring lead. The lead owns worker creation,
    /// while this path retains the original user request as the native input authority.
    func forwardProjectTaskToLead(
        _ action: OrchestratorAction, context: inout ActionContext,
        execution: CockpitCompanionExecution? = nil,
    ) async throws -> String {
        guard !context.forwardedProjectTask,
              let requestID = context.requestID,
              context.scheduledRun == nil,
              let message = orchestration?.state.chat?.first(where: {
                  $0.id == requestID && Self.isProjectTaskUserMessage($0, context: context)
              }),
              let task = action.task?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty,
              let project = Self.resolveProject(action.project, in: projectController.listedProjects),
              project.id != projectController.chatContainer?.id else {
            throw NativeControlError(
                "Projektauftrag braucht eine direkte Nutzeranfrage, einen eindeutigen Projektbezug und Text.",
            )
        }
        try requireRouting(toProject: project, context: context)
        context.forwardedProjectTask = true
        let brief = "Auftrag vom Cockpit-Orchestrator für ausschließlich \(project.name). "
            + "Koordiniere die Arbeit über eigene Worker-Sessions mit nativen Goals und prüfe ihre Rückgaben. "
            + "Bearbeite Projektdateien nicht selbst.\n\nNutzeranfrage:\n\(message.text)\n\n"
            + "Projektbezogener Auftrag:\n\(task)"
        try execution?.require()
        let wake = leadWakeNotice(projectID: project.id)
        let outcome = await sendAutomaticProjectLeadRequest(
            brief, projectID: project.id, requestID: requestID, execution: execution,
            sourceIsCurrent: { execution?.isCurrent != false },
        )
        switch outcome {
        case .delivered:
            return "Projektauftrag für \(project.name) nativ angenommen; Worker-Start und Ergebnis separat prüfen."
        case let .waitingForFreeInput(receipt):
            return "Projektauftrag für \(project.name) vorgemerkt; wartet auf freie Lead-Eingabe. Beleg: \(receipt)."
                + wake
        case let .awaitingAcceptance(receipt):
            return "Projektauftrag für \(project.name) wird dem Lead zugestellt. Beleg: \(receipt)." + wake
        case let .deliveryUnclear(receipt, detail):
            throw NativeControlError("\(detail) Originalbeleg \(receipt) prüfen; nicht erneut starten.")
        case let .failed(detail):
            throw NativeControlError(detail)
        }
    }

    /// Only an explicit new-session request may bypass the lead for a direct orchestrator turn.
    func shouldForwardProjectSessionStartToLead(context: ActionContext) -> Bool {
        guard context.scheduledRun == nil,
              let requestID = context.requestID,
              let message = orchestration?.state.chat?.first(where: {
                  $0.id == requestID && Self.isProjectTaskUserMessage($0, context: context)
              }) else { return false }
        return !OrchestratorRouting.asksForNewSession(message.text)
    }

    /// A typed @o request keeps its origin for references and has the user's own action authority.
    static func isProjectTaskUserMessage(_ message: OrchestrationChatMessage, context: ActionContext) -> Bool {
        guard message.role == .user, !message.isCockpitEvent, message.provenance == nil else { return false }
        if let origin = context.origin {
            return context.userDirected && message.isUserSessionRequest && message.originSessionID == origin
        }
        return message.sessionOrigin == nil && message.originSessionID == nil
    }
}
