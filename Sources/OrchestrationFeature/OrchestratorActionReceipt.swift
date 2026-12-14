import Foundation

/// Acknowledges the native operation, never the model's intention to perform it.
public struct OrchestratorActionReceipt: Sendable {
    public let text: String
    public let failed: Bool
    /// Actual durable journal states, including unknown launch; no inferred native Goal receipt.
    public let nativeInstructions: [NativeInstructionReceipt]

    public init(text: String, failed: Bool = false, nativeInstructions: [NativeInstructionReceipt] = []) {
        self.text = text
        self.failed = failed
        self.nativeInstructions = nativeInstructions
    }
}

import CoreDomain
