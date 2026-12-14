import CompanionAPI
import CryptoKit
import Foundation

extension CompanionSync {
    /// Keep file bytes out of the mirrored disk cache, including malformed or legacy results.
    func consumingFileReply(_ envelope: CompanionEnvelope) -> CompanionEnvelope {
        guard envelope.kind == .commandResult,
              var result = try? envelope.decode(CompanionCommandResult.self), let reply = result.fileReply else {
            return envelope
        }
        receivedFiles = receivedFiles.filter { $0.value.isValid() }
        if result.outcome == .executed, reply.requestID == result.commandID, reply.isValid(),
           case let .authenticated(authentication) = envelope.origin,
           authentication.payloadDigest == Data(SHA256.hash(data: envelope.payload)),
           reply.pairID == authentication.pairID, reply.epoch == authentication.epoch,
           reply.recipientID == authentication.recipientID, receivedFiles.count < 8 {
            receivedFiles[result.commandID] = reply
        }
        result.fileReply = nil
        return (try? CompanionEnvelope.encode(result, updatedAt: envelope.updatedAt))
            ?? CompanionEnvelope(
                kind: envelope.kind,
                id: envelope.id,
                schemaVersion: 0,
                updatedAt: envelope.updatedAt,
                payload: Data(),
            )
    }

    func containsFileReference(_ reference: CompanionFileReference) -> Bool {
        guard reference.isCurrent(), let session = sessions[reference.source.sessionID],
              session.sourceAccountID == reference.source.accountID,
              session.sourceThreadID == reference.source.threadID else { return false }
        return session.fileLinks?.contains(reference) == true
    }

    func takeFileReply(for command: CompanionCommand) throws -> CompanionFileReply? {
        guard let reply = receivedFiles.removeValue(forKey: command.commandID) else { return nil }
        guard reply.reference == command.fileRequest, reply.requestID == command.commandID,
              reply.isValid(), containsFileReference(reply.reference) else {
            throw CompanionFileFailure.changed
        }
        return reply
    }
}
