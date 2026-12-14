import Foundation

@MainActor
public protocol VoiceInputService: AnyObject {
    var events: AsyncStream<VoiceInputEvent> { get }

    func supportedLocaleIdentifiers() async -> [String]
    func start(
        localeIdentifier: String,
        recognitionContext: VoiceInputRecognitionContext,
    ) async throws
    func stop()
    func cancel()
    /// The API key of a cloud speech service, if this service can use one.
    var cloudCredentials: (any VoiceCloudCredentialStoring)? { get }
}

public extension VoiceInputService {
    var cloudCredentials: (any VoiceCloudCredentialStoring)? {
        nil
    }
}

/// Keeps the API key of a cloud speech service; the key itself never leaves the store.
@MainActor
public protocol VoiceCloudCredentialStoring: AnyObject {
    var hasKey: Bool { get }
    func save(_ key: String) throws
    func remove()
}

public struct VoiceInputRecognitionContext: Equatable, Sendable {
    public let projectName: String?
    public let projectRootPath: String?
    public let workingDirectoryPath: String?
    public let customTerms: [String]
    public let prefersPreciseLocalTranscription: Bool

    public init(
        projectName: String? = nil,
        projectRootPath: String? = nil,
        workingDirectoryPath: String? = nil,
        customTerms: [String] = [],
        prefersPreciseLocalTranscription: Bool = true,
    ) {
        self.projectName = projectName
        self.projectRootPath = projectRootPath
        self.workingDirectoryPath = workingDirectoryPath
        self.customTerms = customTerms
        self.prefersPreciseLocalTranscription = prefersPreciseLocalTranscription
    }

    public static let localDefault = Self()
}

public struct VoiceInputServiceError: Error, Equatable, LocalizedError, Sendable {
    public let failure: VoiceInputFailure

    public init(_ failure: VoiceInputFailure) {
        self.failure = failure
    }

    public var errorDescription: String? {
        failure.message
    }
}
