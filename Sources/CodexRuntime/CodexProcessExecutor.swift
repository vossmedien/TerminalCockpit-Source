import Darwin
import Foundation

public struct CodexProcessOutput: Equatable, Sendable {
    public let status: Int32
    public let stdout: Data
    public let stderr: Data

    public init(status: Int32, stdout: Data, stderr: Data) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }
}

public protocol CodexProcessExecuting: Sendable {
    func run(
        executable: URL,
        arguments: [String],
        environment: [String: String]?,
        timeout: Duration,
    ) async throws -> CodexProcessOutput
}

public struct CodexProcessExecutor: CodexProcessExecuting {
    public init() {}

    public func run(
        executable: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        timeout: Duration = .seconds(5),
    ) async throws -> CodexProcessOutput {
        let task = Task.detached(priority: .utility) {
            let execution = try CodexProcessExecution(
                executable: executable,
                arguments: arguments,
                environment: environment,
            )
            return try await execution.run(timeout: timeout)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

public enum CodexProcessError: Error, Equatable, LocalizedError, Sendable {
    case outputTooLarge
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .outputTooLarge: String(
                localized: "Die Prozessausgabe überschreitet die Sicherheitsgrenze.",
                bundle: .main,
            )
        case .timedOut: String(localized: "Der Prozess hat das Zeitlimit überschritten.", bundle: .main)
        }
    }
}
