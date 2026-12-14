import CryptoKit
import Foundation

public struct CompanionPairingEndpoint: Equatable, Sendable {
    public let installationID: UUID
    public let agreementPublicKey: Data

    public init(installationID: UUID, agreementPublicKey: Data) throws {
        guard agreementPublicKey.count == 32 else { throw CompanionSecurityFailure.invalidKey }
        _ = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: agreementPublicKey)
        self.installationID = installationID
        self.agreementPublicKey = agreementPublicKey
    }
}

/// Pending transcript, not trusted pairing. Bootstrap secret reaches the phone out of band (QR).
/// Both devices still need visible confirmation; a matching proof alone grants no command rights.
public struct CompanionPairingTranscript: Equatable, Sendable {
    public let pairID: UUID
    public let epoch: UInt64
    public let mac: CompanionPairingEndpoint
    public let phone: CompanionPairingEndpoint
    public let challenge: Data
    public let issuedAtMilliseconds: UInt64
    public let expiresAtMilliseconds: UInt64

    public init(
        pairID: UUID, epoch: UInt64, mac: CompanionPairingEndpoint, phone: CompanionPairingEndpoint,
        challenge: Data, issuedAtMilliseconds: UInt64, expiresAtMilliseconds: UInt64,
    ) throws {
        guard epoch > 0, mac.installationID != phone.installationID, challenge.count == 32,
              expiresAtMilliseconds >= issuedAtMilliseconds,
              expiresAtMilliseconds - issuedAtMilliseconds <= 120_000 else {
            throw CompanionSecurityFailure.malformed
        }
        self.pairID = pairID
        self.epoch = epoch
        self.mac = mac
        self.phone = phone
        self.challenge = challenge
        self.issuedAtMilliseconds = issuedAtMilliseconds
        self.expiresAtMilliseconds = expiresAtMilliseconds
    }

    public func validate(nowMilliseconds: UInt64) throws {
        let future = issuedAtMilliseconds > nowMilliseconds ? issuedAtMilliseconds - nowMilliseconds : 0
        guard future <= 60000, nowMilliseconds <= expiresAtMilliseconds else {
            throw CompanionSecurityFailure.expired
        }
    }

    func encoded() -> Data {
        var writer = CompanionCanonicalWriter()
        writer.integer(1, width: 2)
        writer.uuid(pairID)
        writer.integer(epoch, width: 8)
        writer.uuid(mac.installationID)
        writer.bytesAppend(mac.agreementPublicKey)
        writer.uuid(phone.installationID)
        writer.bytesAppend(phone.agreementPublicKey)
        writer.bytesAppend(challenge)
        writer.integer(issuedAtMilliseconds, width: 8)
        writer.integer(expiresAtMilliseconds, width: 8)
        return Data("TCPPAIR1".utf8) + writer.bytes
    }
}
