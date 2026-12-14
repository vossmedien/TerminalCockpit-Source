import Foundation

/// The feature owns Git requests; the app injects the native process adapter.
public protocol GitCommandExecuting: Sendable {
    func execute(_ request: GitCommandRequest) async throws -> GitCommandResult
}

public struct GitCommandRequest: Sendable {
    public let directory: URL
    public let arguments: [String]
    public let timeout: TimeInterval
    public let outputLimit: Int
    public let changesRepository: Bool
    /// Checked synchronously by the process adapter immediately before launch, after queueing.
    public let authorizeLaunch: (@Sendable () throws -> Void)?
    /// Revalidated after preparation, before the synchronous cancellation and launch boundary.
    public let authorizeAsyncLaunch: (@Sendable () async throws -> Void)?

    public init(
        directory: URL, arguments: [String], timeout: TimeInterval = 10,
        outputLimit: Int = 1_048_576, changesRepository: Bool = false,
        authorizeLaunch: (@Sendable () throws -> Void)? = nil,
        authorizeAsyncLaunch: (@Sendable () async throws -> Void)? = nil,
    ) {
        self.directory = directory
        self.arguments = arguments
        self.timeout = timeout
        self.outputLimit = outputLimit
        self.changesRepository = changesRepository
        self.authorizeLaunch = authorizeLaunch
        self.authorizeAsyncLaunch = authorizeAsyncLaunch
    }
}

public struct GitCommandResult: Sendable {
    public let status: Int32
    public let stdout: Data
    public let stderr: Data
    public let stdoutTruncated: Bool
    public let stderrTruncated: Bool

    public init(status: Int32, stdout: Data, stderr: Data, stdoutTruncated: Bool, stderrTruncated: Bool) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
        self.stdoutTruncated = stdoutTruncated
        self.stderrTruncated = stderrTruncated
    }
}

public enum GitExecutionError: Error, LocalizedError, Sendable {
    case invalidRequest
    case unavailable
    case interrupted(mayHaveChangedRepository: Bool)
    case incompleteOutput
    case failed(status: Int32, detail: String)

    public var errorDescription: String? {
        switch self {
        case .invalidRequest: "Ungültige Git-Anfrage."
        case .unavailable: "Git ist nicht erreichbar."
        case let .interrupted(uncertain): uncertain
            ? "Git wurde unterbrochen. Der Ausgang der Änderung ist unbekannt; Arbeitsbaum erneut prüfen."
            : "Git-Abfrage wurde unterbrochen."
        case .incompleteOutput: "Git-Ausgabe ist unvollständig."
        case let .failed(status, detail): "Git ist mit Status \(status) fehlgeschlagen: \(detail)"
        }
    }
}
