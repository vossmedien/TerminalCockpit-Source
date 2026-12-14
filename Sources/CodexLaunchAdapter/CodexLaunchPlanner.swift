import CodexRuntime
import Foundation
import SessionFeature
import TerminalAPI

public actor CodexLaunchPlanner: CodexLaunchPlanning {
    private let environmentCache: LoginShellEnvironmentCache
    private let locator: CodexExecutableLocator
    private let inspector: CodexRuntimeInspector

    public init(
        environmentCache: LoginShellEnvironmentCache = LoginShellEnvironmentCache(),
        locator: CodexExecutableLocator = CodexExecutableLocator(),
        inspector: CodexRuntimeInspector = CodexRuntimeInspector(),
    ) {
        self.environmentCache = environmentCache
        self.locator = locator
        self.inspector = inspector
    }

    public func makePlan(
        for request: CodexLaunchRequest,
        forceEnvironmentRefresh: Bool = false,
    ) async throws -> CodexLaunchPlan {
        let snapshot = try await environmentCache.snapshot(forceRefresh: forceEnvironmentRefresh)
        var environment = snapshot.values
        environment.merge(request.environmentOverrides) { _, override in override }
        let executable = try locator.locate(environment: environment)
        _ = try await inspector.inspect(
            executableURL: executable.url,
            environment: environment,
        )
        let configuration = TerminalLaunchConfiguration(
            executable: executable.url,
            arguments: request.arguments,
            workingDirectory: request.workingDirectory.standardizedFileURL.resolvingSymlinksInPath(),
            environment: environment,
            scrollbackLines: request.scrollbackLines,
        )
        try configuration.validate()
        return CodexLaunchPlan(configuration: configuration)
    }
}
