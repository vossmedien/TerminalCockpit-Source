import CryptoKit
import Foundation

/// Transient out-of-band bootstrap only. Never store or send its encoded form via CloudKit/logs.
public struct CompanionPairingOffer: Sendable {
    public let pairID: UUID
    public let epoch: UInt64
    public let mac: CompanionPairingEndpoint
    public let challenge: Data
    public let issuedAtMilliseconds: UInt64
    public let expiresAtMilliseconds: UInt64
    let bootstrap: SymmetricKey

    init(
        pairID: UUID, epoch: UInt64, mac: CompanionPairingEndpoint, challenge: Data,
        issuedAtMilliseconds: UInt64, expiresAtMilliseconds: UInt64, bootstrap: SymmetricKey,
    ) throws {
        guard epoch > 0, challenge.count == 32, bootstrap.bitCount == 256,
              expiresAtMilliseconds >= issuedAtMilliseconds,
              expiresAtMilliseconds - issuedAtMilliseconds <= 120_000 else {
            throw CompanionSecurityFailure.malformed
        }
        self.pairID = pairID
        self.epoch = epoch
        self.mac = mac
        self.challenge = challenge
        self.issuedAtMilliseconds = issuedAtMilliseconds
        self.expiresAtMilliseconds = expiresAtMilliseconds
        self.bootstrap = bootstrap
    }

    func validate(now: UInt64) throws {
        let future = issuedAtMilliseconds > now ? issuedAtMilliseconds - now : 0
        guard future <= 60000, now <= expiresAtMilliseconds else { throw CompanionSecurityFailure.expired }
    }

    func transcript(phone: CompanionPairingEndpoint) throws -> CompanionPairingTranscript {
        try .init(
            pairID: pairID, epoch: epoch, mac: mac, phone: phone, challenge: challenge,
            issuedAtMilliseconds: issuedAtMilliseconds, expiresAtMilliseconds: expiresAtMilliseconds,
        )
    }

    func matches(_ transcript: CompanionPairingTranscript) -> Bool {
        transcript.pairID == pairID && transcript.epoch == epoch && transcript.mac == mac
            && transcript.challenge == challenge && transcript.issuedAtMilliseconds == issuedAtMilliseconds
            && transcript.expiresAtMilliseconds == expiresAtMilliseconds
    }
}
