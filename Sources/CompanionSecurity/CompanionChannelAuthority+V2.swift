import CryptoKit
import Foundation
import Synchronization

/// TCPPAIR2 confirmations (ADR 0036), kept apart from the v1 methods.
extension CompanionChannelAuthority {
    /// MAC under this role's in-memory confirmation key from the flow, never a channel key.
    func confirmLocallyV2(pairID: UUID, digest: Data, key: SymmetricKey, nowMilliseconds: UInt64) throws -> Data {
        try state.withLock { current in
            let index = try pendingIndex(current, pairID: pairID, digest: digest, now: nowMilliseconds)
            let pair = current.registry.pairs[index]
            guard !pair.localConfirmed, key.bitCount == 256 else { throw CompanionPairingFailure.confirmationMismatch }
            let proof = Data(HMAC<SHA256>.authenticationCode(
                for: confirmationBytesV2(pair, role: pair.localRole), using: key,
            ))
            current.registry.pairs[index].localConfirmed = true
            try activateIfConfirmed(&current, index: index)
            try persist(&current)
            return proof
        }
    }

    func confirmPeerV2(pairID: UUID, digest: Data, proof: Data, key: SymmetricKey, nowMilliseconds: UInt64) throws {
        try state.withLock { current in
            let index = try pendingIndex(current, pairID: pairID, digest: digest, now: nowMilliseconds)
            let pair = current.registry.pairs[index]
            let peerRole: UInt8 = pair.localRole == 1 ? 2 : 1
            guard !pair.peerConfirmed, key.bitCount == 256, proof.count == 32,
                  HMAC<SHA256>.isValidAuthenticationCode(
                      proof, authenticating: confirmationBytesV2(pair, role: peerRole), using: key,
                  ) else { throw CompanionPairingFailure.confirmationMismatch }
            current.registry.pairs[index].peerConfirmed = true
            try activateIfConfirmed(&current, index: index)
            try persist(&current)
        }
    }

    private func confirmationBytesV2(_ pair: CompanionPairRegistry.Pair, role: UInt8) -> Data {
        var writer = CompanionCanonicalWriter()
        writer.bytesAppend(Data("TCPPAIR2.confirm".utf8))
        writer.integer(UInt64(role), width: 1)
        writer.uuid(pair.pairID)
        writer.bytesAppend(pair.transcriptDigest)
        return writer.bytes
    }
}

extension CompanionChannelAuthority {
    /// Called after the evidence is durable: channel keys of never-active pairs are no longer
    /// needed. Best effort; a key left behind is unused and does not block pairing.
    func removeChannelKeys(of pairs: [CompanionPairRegistry.Pair]) {
        for pair in pairs {
            for direction in CompanionSecureDirection.allCases {
                try? secrets.remove(.channelKey(pairID: pair.pairID, epoch: pair.epoch, direction: direction))
            }
        }
    }
}
