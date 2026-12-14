import CoreDomain
import Foundation

/// Private transport capability of an already prepared native session server.
/// It is never persisted in question, Inbox or notification metadata.
public struct CodexNativeSessionConnection: Sendable {
    public let arguments: [String]
    public let environment: [String: String]
    public let runtimeIdentifier: String
    public let sessionID: SessionID?
    /// The Cockpit's compaction threshold for a lead's or worker's new thread; nil keeps Codex's own.
    public var autoCompactTokenLimit: Int?

    public init(
        arguments: [String], environment: [String: String], runtimeIdentifier: String, sessionID: SessionID? = nil,
    ) {
        self.arguments = arguments
        self.environment = environment
        self.runtimeIdentifier = runtimeIdentifier
        self.sessionID = sessionID
    }
}

/// Ephemeral evidence from a successful native thread/start, never from a requested profile.
/// The original account/session/thread/CWD and native generation cannot be retargeted by launch copies.
public struct CodexNativeCoordinationStartup: Equatable, Sendable {
    public let accountID: AccountID
    public let sessionID: SessionID
    public let threadID: String
    public let workingDirectory: URL
    public let configuration: Data
    public let runtimeIdentifier: String

    public init(
        accountID: AccountID, sessionID: SessionID, threadID: String, workingDirectory: URL,
        configuration: Data, runtimeIdentifier: String,
    ) {
        self.accountID = accountID
        self.sessionID = sessionID
        self.threadID = threadID
        self.workingDirectory = workingDirectory
        self.configuration = configuration
        self.runtimeIdentifier = runtimeIdentifier
    }

    public func matches(
        accountID: AccountID, sessionID: SessionID, threadID: String, workingDirectory: URL,
        runtimeIdentifier: String,
    ) -> Bool {
        self.accountID == accountID && self.sessionID == sessionID && self.threadID == threadID
            && self.workingDirectory.standardizedFileURL == workingDirectory.standardizedFileURL
            && self.runtimeIdentifier == runtimeIdentifier
    }
}

/// The optional question observer cannot yet subscribe to this thread on the existing server.
/// A retained terminal may still be reattached through its independently verified host process.
public enum CodexNativeQuestionBindingError: Error, Sendable {
    case threadNotLoaded
}

public protocol CodexNativeQuestionConnecting: CodexNativeWaitingObserving {
    /// Existing account-scoped tool overrides for both new starts and authorized cold resumes.
    func nativeSessionConfiguration(_ configuration: Data) async throws -> Data
    func nativeSessionConfiguration(_ configuration: Data, coordinationOnly: Bool) async throws -> Data
    func startRemoteSession(
        connection: CodexNativeSessionConnection, workingDirectory: URL, model: String?, reasoningEffort: String?,
        permissions: SessionPermissionConfiguration, configuration: Data, developerInstructions: String?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> CodexCreatedSession
    /// Subscribe only to this server's already loaded thread, without configuration overrides.
    func bindNativeQuestionSession(threadID: String, connection: CodexNativeSessionConnection) async throws
    func nativeAsyncQuestionEvents(threadID: String) async -> AsyncStream<CodexNativeWaitingSnapshot>?
    /// A true result requires the exact native user-message event, not merely an RPC acknowledgement.
    func answerNativeAsyncQuestion(
        threadID: String, occurrenceID: String, connectionID: String, answer: String,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool
}

public extension CodexNativeQuestionConnecting {
    /// Older transports may retain ordinary sessions; a lead requires the native scoped configuration.
    func nativeSessionConfiguration(_ configuration: Data, coordinationOnly: Bool) async throws -> Data {
        guard !coordinationOnly else { throw CodexInstructionSourceError.runtimeUnavailable }
        return try await nativeSessionConfiguration(configuration)
    }
}
