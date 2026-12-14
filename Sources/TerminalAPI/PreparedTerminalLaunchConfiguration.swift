import Foundation

/// A launch configuration whose filesystem and bounded-input checks completed off the UI actor.
public struct PreparedTerminalLaunchConfiguration: Equatable, Sendable {
    public let configuration: TerminalLaunchConfiguration

    private init(configuration: TerminalLaunchConfiguration) {
        self.configuration = configuration
    }

    public static func prepare(
        _ configuration: TerminalLaunchConfiguration,
    ) async throws -> Self {
        let validation = Task.detached(priority: .userInitiated) {
            try configuration.validate()
            try Task.checkCancellation()
            return Self(configuration: configuration)
        }
        return try await withTaskCancellationHandler {
            try await validation.value
        } onCancel: {
            validation.cancel()
        }
    }
}
