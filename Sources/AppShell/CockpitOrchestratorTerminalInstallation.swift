import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature
import TerminalAPI

extension CockpitRootView {
    func coordinatorTerminalConnection(accountID: AccountID, threadID: String) async throws
        -> OrchestrationTerminalConnection {
        guard let orchestration, let orchestrationConnector, let sessionCommands else {
            throw OrchestrationError.unavailable
        }
        let historyID = orchestration.state.settings.orchestratorHistoryAccountID ?? accountID
        try await orchestrationConnector.bindCoordinatorHistory(accountID: accountID, historyAccountID: historyID)
        await sessionCommands.bindThreadHistory(accountID: accountID, threadID: threadID, historyAccountID: historyID)
        return try await orchestrationConnector.terminalConnection(accountID: accountID)
    }

    func installCoordinatorTerminal(
        _ launch: CodexSessionLaunch, accountID: AccountID, threadID: String, terminal: any TerminalSession,
    ) async throws {
        let descriptor = WorkspaceSession(
            id: SessionID(), threadID: threadID, projectID: ProjectID(), accountID: accountID,
            project: String(localized: "Orchestrierung", bundle: .main), session: launch.title,
            account: launch.account.name, model: launch.model ?? "Standardmodell",
            reasoning: launch.reasoningEffort ?? "Standard",
            permissions: .restrictiveFallback, path: launch.workingDirectory.path, activity: .starting,
            transcript: [],
        )
        let runtime = WorkspaceSessionRuntime(
            descriptor: descriptor,
            terminal: terminal,
            registry: TerminalSurfaceRegistry(),
        )
        try await runtime.replaceDescriptor(descriptor, configuration: launch.plan.configuration)
        orchestrationTerminal = runtime
    }
}
