import CoreDomain
import Foundation

public extension OrchestrationRuntimeSnapshot {
    /// `configuredProvider` of a Claude Code tile.
    static let claudeProvider = "claude"
}

public extension OrchestrationSessionContext {
    func withModel(_ model: OrchestrationModelSelection?) -> Self {
        .init(
            identity: identity, title: title, workingDirectory: workingDirectory, model: model,
            permissions: permissions, backendConfiguration: backendConfiguration,
            instructionSources: instructionSources, usesTerminalInput: usesTerminalInput,
        )
    }
}
