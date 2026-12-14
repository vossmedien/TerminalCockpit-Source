import CompanionAPI
import Foundation

struct CompanionPendingFileReply {
    let reply: CompanionFileReply
    let authorize: @MainActor @Sendable () async throws -> Void
    let generation: UUID
}

public extension CompanionBridge {
    /// Only a live authenticated file command may attach bytes to its outgoing result.
    /// The ledger remains byte-free; the final source/channel fence runs immediately before upload.
    func recordFileReply(
        _ reply: CompanionFileReply, for command: CompanionCommand,
        authorize: @escaping @MainActor @Sendable () async throws -> Void,
    ) throws {
        guard !isDisconnecting, commandJobs[command.commandID] != nil,
              command.action == .readSessionFile, command.fileRequest == reply.reference,
              reply.requestID == command.commandID, reply.isValid(),
              let permit = executionPermit(kind: .command, id: command.commandID),
              reply.pairID == permit.authentication.pairID, reply.epoch == permit.authentication.epoch,
              reply.recipientID == permit.authentication.senderID else { throw CompanionFileFailure.denied }
        try permit.validate()
        fileReplies = fileReplies.filter { $0.value.reply.isValid() }
        // At most 4.8 MB transient data. Higher concurrency should use explicit admission, not a larger ledger.
        guard fileReplies.count < 8 else { throw CompanionFileFailure.unavailable }
        fileReplies[command.commandID] = .init(reply: reply, authorize: authorize, generation: connectionGeneration)
    }

    internal func publishCommandResultWithFile(_ receipt: CompanionCommandResult) async throws {
        let generation = connectionGeneration
        var transmitted = receipt
        if let pending = fileReplies[receipt.commandID] {
            do {
                try await pending.authorize()
                guard pending.generation == generation, pending.reply.isValid() else {
                    throw CompanionFileFailure.changed
                }
                transmitted.fileReply = pending.reply
            } catch {
                // A vanished source settles this read without bytes; unrelated commands keep flowing.
                transmitted.detail = CompanionFileFailure.unavailable.localizedDescription
            }
        }
        guard !isDisconnecting, generation == connectionGeneration else { throw CancellationError() }
        try await transport.save([CompanionEnvelope.encode(transmitted)])
        fileReplies[receipt.commandID] = nil
    }
}
