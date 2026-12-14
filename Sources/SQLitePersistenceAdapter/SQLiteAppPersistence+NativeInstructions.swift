import CoreDomain
import PersistenceAPI

extension SQLiteAppPersistence: NativeInstructionPersistence {
    public func nativeInstruction(intentID: String) throws -> NativeInstructionRecord? {
        try NativeInstructionStore(connection: connection).record(intentID: intentID)
    }

    public func claimNativeInstruction(_ record: NativeInstructionRecord) throws -> NativeInstructionRecord {
        try NativeInstructionStore(connection: connection).claim(record)
    }

    public func nativeInstructions(limit: Int) throws -> [NativeInstructionRecord] {
        try NativeInstructionStore(connection: connection).records(limit: limit, pendingOnly: false)
    }

    public func pendingNativeInstructions(
        limit: Int, after: NativeInstructionReceipt?,
    ) throws -> [NativeInstructionRecord] {
        try NativeInstructionStore(connection: connection).records(limit: limit, pendingOnly: true, after: after)
    }

    public func transitionNativeInstruction(
        _ receipt: NativeInstructionReceipt, expectedRevision: Int,
    ) throws -> Bool {
        try NativeInstructionStore(connection: connection).transition(receipt, expectedRevision: expectedRevision)
    }

    public func rebindNativeInstructionAccount(
        _ receipt: NativeInstructionReceipt, expectedRevision: Int,
    ) async throws -> Bool {
        try NativeInstructionStore(connection: connection).rebindAccount(
            receipt, expectedRevision: expectedRevision,
        )
    }
}
