import CompanionAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI

extension CockpitRootView {
    static func boundCompanionAction(
        _ original: OrchestratorAction, index: Int, execution: CockpitCompanionExecution,
    ) throws -> OrchestratorAction {
        var action = original
        if action.handoffID == nil {
            guard let requestID = execution.permit.authentication.requestID else {
                throw CompanionEnvelopeFailure.invalidIdentity
            }
            action.handoffID = companionChatInstructionID(
                requestID: requestID, index: index,
            ).uuidString
        }
        return action
    }

    func companionLaunchIntent(_ action: OrchestratorAction, context: ActionContext) -> String? {
        guard let id = action.handoffID ?? action.workDraft?.workPackageID.rawValue.uuidString else { return nil }
        let isChat = action.kind == .startChat || (action.kind == .startSession && (
            Self.startsChat(action, projects: projectController.listedProjects)
                || startsChat(fromChat: action, origin: context.origin)
        ))
        return "worker-handoff:" + (isChat ? CockpitChats.reportID(id.lowercased()) : id)
    }

    /// Uses the existing planned-launch journal, so an uncertain start is never replayed.
    func startCompanionChat(
        _ original: OrchestratorAction,
        execution: CockpitCompanionExecution,
    ) async throws -> String {
        try execution.require()
        guard let container = projectController.chatContainer, let handoff = original.handoffID else {
            throw CockpitChats.notReady
        }
        let provider = try WorkerProvider.requested(original.provider)
        let account = try workerExecutionAccount(original, provider: provider, parent: nil, explicit: nil)
        let title = CockpitChats.title(for: original)
        let delegation = CockpitChats.reportID(handoff.lowercased())
        var action = original
        action.role = title
        action.task = Self.withProjectPaths(
            original.task ?? original.goal ?? "",
            projects: projectController.listedProjects,
        )
        let folder = try await companionChatFolder(
            action, title: title, delegation: delegation, container: container, execution: execution,
        )
        try execution.require()
        let tile = try await startWorkerHandoff(
            action, parent: nil, project: container, provider: provider, accountID: account,
            delegation: delegation, base: folder, inChat: true, execution: execution,
        )
        try execution.require()
        guard var worker = CockpitOrchestratorWorkers.all()[delegation], worker.tile == tile.rawValue else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        worker.isChat = true
        worker.byOrchestrator = true
        CockpitOrchestratorWorkers.remember(worker, delegation: delegation)
        return "Chat „\(title)“ angelegt: Kachel-ID \(tile.rawValue.uuidString). "
            + "Erster Auftrag über vorhandenen Zustellbeleg."
    }

    private func companionChatFolder(
        _ action: OrchestratorAction, title: String, delegation: String, container: PersistedProject,
        execution: CockpitCompanionExecution,
    ) async throws -> String {
        if let record = try await NativeInstructionJournal.shared.lookup("worker-handoff:" + delegation) {
            try execution.require()
            guard let plan = record.receipt.launchPlan,
                  record.receipt.target.projectID == container.id,
                  try plan.contractDigest == Self.workerContractDigest(action) else {
                throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
            }
            return plan.workingDirectory
        }
        try execution.require()
        return try await makeChatFolder(
            title: title, shortID: String(delegation.dropFirst(5)), in: container,
            authorize: execution.authorizeStorage,
        )
    }
}
