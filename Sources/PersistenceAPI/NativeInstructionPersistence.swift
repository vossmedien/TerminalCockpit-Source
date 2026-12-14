import CoreDomain

/// Journal for the existing native input queue. Successful mutation returns only after the
/// transaction is durable. A failed/uncertain write never authorizes transport input.
public protocol NativeInstructionPersistence: Sendable {
    func nativeInstruction(intentID: String) async throws -> NativeInstructionRecord?

    /// Insert-if-absent on intentID. Returns the existing immutable record unchanged on a
    /// repeated claim; the caller must reject a conflicting digest, target or sender.
    /// New records obey NativeInstructionRecord bounds and the atomic maximumPending limit
    /// for waiting/sending records. Existing intents remain queryable when admission is full.
    func claimNativeInstruction(_ record: NativeInstructionRecord) async throws -> NativeInstructionRecord

    /// Bounded, newest queuedAt then receiptID first, including unknown/terminal receipts.
    func nativeInstructions(limit: Int) async throws -> [NativeInstructionRecord]

    /// One bounded page of all unresolved inputs and Goal observations, oldest queuedAt then
    /// receiptID first. Continue strictly after the last receipt until a short page is returned.
    /// Includes submitted/unknown without Goal requests; loading them never authorizes replay.
    func pendingNativeInstructions(
        limit: Int, after: NativeInstructionReceipt?,
    ) async throws -> [NativeInstructionRecord]

    /// Changes receipt metadata only, preserving receiptID/intentID/digest/target/queuedAt/body.
    /// Requires matching persisted revision and receipt.revision == expectedRevision + 1.
    /// Invalid phase transitions throw; a competing revision returns false.
    func transitionNativeInstruction(
        _ receipt: NativeInstructionReceipt, expectedRevision: Int,
    ) async throws -> Bool

    /// Moves one still-unsent lead input to the same lead on another account after an account
    /// transfer. Preserves receiptID/intentID/digest/target thread/queuedAt/body; only the account
    /// and its project-lead auth change. A competing revision or any send trace returns false.
    func rebindNativeInstructionAccount(
        _ receipt: NativeInstructionReceipt, expectedRevision: Int,
    ) async throws -> Bool
}

public extension NativeInstructionPersistence {
    func pendingNativeInstructions(limit: Int) async throws -> [NativeInstructionRecord] {
        try await pendingNativeInstructions(limit: limit, after: nil)
    }

    /// A store without an account-transfer rebind leaves the input with its original recipient.
    func rebindNativeInstructionAccount(
        _: NativeInstructionReceipt, expectedRevision _: Int,
    ) async throws -> Bool {
        false
    }
}
