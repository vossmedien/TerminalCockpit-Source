import CodexAPI
import CoreDomain
import Foundation
import TerminalAPI

public extension SessionCommandCoordinator {
    func remoteLaunch(_ request: CodexRemoteSessionLaunchRequest) async throws -> CodexSessionLaunch {
        let commander = try await threadCommander(accountID: request.accountID, threadID: request.session.threadID)
        let launch = try await launch(
            created: request.session,
            fallbackTitle: request.session.name ?? "Codex",
            reasoningEffort: request.configuration.reasoning,
            permissions: request.configuration.permissions,
            memory: request.configuration.memory,
            commander: commander,
        )
        let original = launch.plan.configuration
        var environment = original.environment
        for key in ["OPENAI_API_KEY", "CODEX_API_KEY", "OPENAI_ACCESS_TOKEN", "CODEX_AUTH_TOKEN"] {
            environment[key] = nil
        }
        environment.merge(request.environment) { _, scoped in scoped }
        let configuration = TerminalLaunchConfiguration(
            // The session app-server owns the resumed thread's configuration. Remote
            // clients reject local permission overrides and must only attach to it.
            executable: original.executable, arguments: request.arguments + ["resume", request.session.threadID],
            workingDirectory: original.workingDirectory, environment: environment,
            scrollbackLines: original.scrollbackLines,
        )
        try configuration.validate()
        return CodexSessionLaunch(
            threadID: launch.threadID, account: launch.account, title: launch.title, model: launch.model,
            reasoningEffort: launch.reasoningEffort, permissions: launch.permissions, memory: launch.memory,
            instructions: launch.instructions, workingDirectory: launch.workingDirectory,
            plan: CodexLaunchPlan(configuration: configuration),
            nativeCoordinationStartup: request.session.nativeCoordinationStartup,
            lastActivityAt: launch.lastActivityAt,
        )
    }
}
