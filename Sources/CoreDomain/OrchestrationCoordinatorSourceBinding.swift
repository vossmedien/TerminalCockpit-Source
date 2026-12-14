import Foundation

/// An observed native coordinator backend, independent of workspace sessions and Goals.
public struct OrchestrationCoordinatorSourceBinding: Codable, Equatable, Sendable {
    public static let environmentKey = "TERMINAL_COCKPIT_COORDINATOR_SOURCE_ID"

    public let sourceID: UUID
    public let accountID: AccountID
    public let threadID: String
    public let workingDirectory: String
    public let runtimeIdentifier: String
    public let generation: UInt64
    public let processIdentifier: Int32
    public let processStartedAtSeconds: UInt64
    public let processStartedAtMicroseconds: UInt64

    public init(
        sourceID: UUID, accountID: AccountID, threadID: String, workingDirectory: String,
        runtimeIdentifier: String, generation: UInt64,
        process: (identifier: Int32, seconds: UInt64, microseconds: UInt64),
    ) {
        self.sourceID = sourceID
        self.accountID = accountID
        self.threadID = threadID
        self.workingDirectory = workingDirectory
        self.runtimeIdentifier = runtimeIdentifier
        self.generation = generation
        processIdentifier = process.identifier
        processStartedAtSeconds = process.seconds
        processStartedAtMicroseconds = process.microseconds
    }
}
