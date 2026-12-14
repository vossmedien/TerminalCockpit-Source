import AutomationDomain
import CoreDomain
import CryptoKit
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature

extension CockpitRootView {
    /// A scheduled chat is a chat-shaped worker on the existing durable launch/input journal.
    func startScheduledChat(_ original: OrchestratorAction, context: ActionContext) async throws -> String {
        guard let run = context.scheduledRun, let authorize = context.authorizeEffect,
              let container = projectController.chatContainer,
              case let .orchestrator(projectID) = run.actionSnapshot.target,
              projectID == nil || projectID == container.id else {
            throw NativeControlError("Die ursprüngliche Terminfreigabe erlaubt keinen projektfremden Chatstart.")
        }
        let delegation = ScheduledOrchestratorInstruction.intentID(for: run, index: context.actionIndex)
        guard original.handoffID == delegation
        else { throw NativeInstructionJournal.conflict(at: #fileID, line: #line) }
        try await authorize()
        let provider = try WorkerProvider.requested(original.provider)
        let account = try unstoppedWorkerAccount(
            original, provider: provider, parent: nil, project: container, explicit: nil,
        )
        let title = CockpitChats.title(for: original)
        var action = try CockpitScheduledWorkerGoal.boundAction(
            Self.scheduledChatAction(original), goal: effectiveWorkerGoal(original),
            intentID: "worker-handoff:" + delegation,
        )
        action.role = title
        action.task = Self.withProjectPaths(
            normalizedWorkerGoal(original.task) ?? effectiveWorkerGoal(original) ?? "",
            projects: projectController.listedProjects,
        )
        let folder = try await scheduledChatFolder(
            action, delegation: delegation, container: container, account: account, authorize: authorize,
        )
        try await authorize()
        let tile = try await startWorkerHandoff(
            action, parent: nil, project: container, provider: provider, accountID: account,
            delegation: delegation, base: folder, inChat: true,
            scheduledRun: run, authorizeEffect: authorize,
        )
        return "Chat „\(title)“ vorgemerkt: Kachel-ID \(tile.rawValue.uuidString). "
            + "Start und erster Auftrag über den ursprünglichen nativen Zustellbeleg."
    }

    private static func scheduledChatAction(_ action: OrchestratorAction) -> OrchestratorAction {
        .init(
            kind: .startChat, project: action.project, provider: action.provider, task: action.task, goal: action.goal,
            worktree: action.worktree, link: action.link, role: action.role, session: action.session, text: action.text,
            contract: action.contract, account: action.account, model: action.model, reasoning: action.reasoning,
            accounts: action.accounts, reservePercent: action.reservePercent, enabled: action.enabled,
            title: action.title, path: action.path, registerExisting: action.registerExisting, jev: action.jev,
            sandboxMode: action.sandboxMode, approvalPolicy: action.approvalPolicy,
            handoffID: action.handoffID, workDraft: action.workDraft, decisionID: action.decisionID,
        )
    }

    private func scheduledChatFolder(
        _ action: OrchestratorAction, delegation: String, container: PersistedProject, account: AccountID,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> String {
        let identity = SHA256.hash(data: Data(delegation.utf8)).map { String(format: "%02x", $0) }.joined()
        let store = ChatStore(root: URL(fileURLWithPath: container.canonicalPath, isDirectory: true))
        let folder = store.root.appending(path: "scheduled-chat-" + identity, directoryHint: .isDirectory)
        if let record = try await NativeInstructionJournal.shared.lookup("worker-handoff:" + delegation) {
            guard let plan = record.receipt.launchPlan,
                  record.receipt.target.projectID == container.id, record.receipt.target.accountID == account,
                  plan.workingDirectory == folder.standardizedFileURL.path,
                  try plan.contractDigest == Self.workerContractDigest(action),
                  plan.requestedGoalDigest == action.goal.map({ CockpitScheduledWorkerPayload.goalDigest($0) }) else {
                throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
            }
            return plan.workingDirectory
        }
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        let rules = CockpitChats.rules(reportID: delegation)
        let files = RuntimeProviderCatalog.instructionFiles
        let authorizeStorage = CockpitGlobalStopPolicy.shared.storageAuthorization(permit)
        let operation = Task.detached(priority: .userInitiated) {
            try await store.makeBoundChatFolder(
                identity: identity, rules: rules, files: files,
                authorize: authorizeStorage,
                authorizeAsync: {
                    try await authorize()
                    try await MainActor.run {
                        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                        try CockpitScopeStopLatch.shared.requireAllowed(session: nil, project: container.id)
                        try CockpitAccountWorkReserve.shared.requireWork(account)
                    }
                },
            ).path
        }
        return try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            operation.cancel()
        }
    }
}
