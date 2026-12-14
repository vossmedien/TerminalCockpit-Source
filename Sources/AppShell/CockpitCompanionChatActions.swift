import CompanionAPI
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    func performCompanionChatActions(
        _ actions: [OrchestratorAction], asking: SessionID?, request: String,
        execution: CockpitCompanionExecution,
    ) async -> OrchestratorActionReceipt {
        let steering = Self.steeringExecution(execution)
        var context = ActionContext(
            origin: asking,
            userDirected: true,
            request: request,
            requestID: execution.permit.authentication.requestID,
        )
        var receipts: [String] = []
        var native: [NativeInstructionReceipt] = []
        for (index, original) in actions.enumerated() {
            do {
                let action = try Self.boundCompanionAction(original, index: index, execution: execution)
                try steering.require()
                if [.sendMessage, .setGoal].contains(action.kind) {
                    let receipt = try await enqueueCompanionChatMessage(
                        action, index: index, context: context, execution: steering,
                    )
                    native.append(receipt)
                    receipts.append(Self.companionChatMessageStatus(receipt))
                    if [.rejected, .failed, .unknown].contains(receipt.phase) {
                        return .init(text: receipts.joined(separator: "\n"), failed: true, nativeInstructions: native)
                    }
                    continue
                }
                let text = try await performCompanionChatAction(action, context: &context, execution: steering)
                receipts.append(text)
                if let intent = companionLaunchIntent(action, context: context),
                   let record = try? await NativeInstructionJournal.shared.lookup(intent) {
                    native.append(record.receipt)
                    receipts.append(Self.workerHandoffStatus(record.receipt))
                }
            } catch {
                // The user reads this on the phone; the action's internal name means nothing there.
                receipts.append(error.localizedDescription)
                return .init(text: receipts.joined(separator: "\n"), failed: true, nativeInstructions: native)
            }
        }
        return .init(
            text: receipts.isEmpty ? "Keine ausführbare Aktion." : receipts.joined(separator: "\n"),
            failed: false, nativeInstructions: native,
        )
    }

    private static func steeringExecution(_ execution: CockpitCompanionExecution) -> CockpitCompanionExecution {
        CockpitCompanionExecution(
            permit: execution.permit, requiredLevel: .steer, target: execution.target,
            validateAccess: execution.validateAccess, lifetime: execution.lifetime,
            stillCurrent: execution.stillCurrent,
        )
    }

    private func performCompanionChatAction(
        _ action: OrchestratorAction, context: inout ActionContext, execution: CockpitCompanionExecution,
    ) async throws -> String {
        try execution.require()
        switch action.kind {
        case .createProject:
            let created = try await createProjectForCoordinator(action, context: context, execution: execution)
            context.createdProjects.insert(created.projectID)
            return created.text
        case .projectTask:
            return try await forwardProjectTaskToLead(action, context: &context, execution: execution)
        case .startSession where !Self.startsChat(action, projects: projectController.listedProjects)
            && !startsChat(fromChat: action, origin: context.origin):
            if shouldForwardProjectSessionStartToLead(context: context) {
                return try await forwardProjectTaskToLead(action, context: &context, execution: execution)
            }
            let id = try await startWorker(action, origin: context.origin, routing: context, execution: execution)
            return "Session gestartet: \(id.rawValue.uuidString)."
        case .startChat, .startSession:
            return try await startCompanionChat(action, execution: execution)
        case .resumeGoal, .pauseSession:
            return try await controlCompanionChatGoal(action, context: context, execution: execution)
        case .setFallbackGroup, .setAccountReserve:
            return try await configureAccountControl(action, execution: execution)
        case .setJev:
            // No actor suspension between authority check and this synchronous settings mutation.
            return try changeJev(action, context: context)
        default:
            // These paths still need their lower-level authority composition; never use the
            // unchecked desktop dispatcher as a fallback after checking only this entry point.
            throw NativeControlError("Diese Aktion unterstützt die gebundene iPhone-Steuerfreigabe noch nicht.")
        }
    }

    private func controlCompanionChatGoal(
        _ action: OrchestratorAction, context: ActionContext, execution: CockpitCompanionExecution,
    ) async throws -> String {
        guard orchestration?.state.settings.mode == .steer else {
            throw NativeControlError("Diese Steuerung braucht den Modus Steuern.")
        }
        let targets = try nativeControlTargets(action.session, includesClaude: true, asking: context.origin)
        guard !targets.isEmpty else { throw NativeControlError("Keine passende Zielsession verfügbar.") }
        var receipts: [String] = []
        for target in targets {
            let bound = execution.targeting(target, stillCurrent: {
                workspaceSessions.first(where: { $0.id == target.id })
                    .map { Self.sameCompanionInstructionBinding(target, $0) } == true
                    && orchestration?.state.settings.mode == .steer
            })
            try bound.require()
            let failure = await (action.kind == .resumeGoal
                ? resumeFromCompanion(target, execution: bound) : pauseFromCompanion(target, execution: bound))
            guard failure == nil else {
                throw NativeControlError("Die native Goal-Steuerung wurde nicht bestätigt; keine Wiederholung.")
            }
            receipts.append("\(target.project) · \(target.session): \(action.kind.rawValue) bestätigt.")
        }
        return receipts.joined(separator: "\n")
    }
}
