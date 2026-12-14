import Foundation

/// Observation of one existing original user chat, never an authority supplied by a prompt or tool caller.
public struct OrchestrationSchedulingChatAccess: Codable, Equatable, Sendable {
    public let requestID: UUID
    public let processorID: UUID
    public let generation: Int
    public let controlGeneration: Int
    public let cancellationGeneration: UInt

    public init(
        requestID: UUID, processorID: UUID, generation: Int,
        controlGeneration: Int, cancellationGeneration: UInt,
    ) {
        self.requestID = requestID; self.processorID = processorID; self.generation = generation
        self.controlGeneration = controlGeneration; self.cancellationGeneration = cancellationGeneration
    }
}
