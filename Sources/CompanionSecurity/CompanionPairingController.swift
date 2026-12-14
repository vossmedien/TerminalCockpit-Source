import CryptoKit
import Foundation

/// Preparation and confirmations only; UI, QR acquisition and native actions are composed outside.
public struct CompanionPairingController: Sendable {
    public struct PendingConfirmation: Equatable, Sendable {
        public let pairID: UUID
        public let transcriptDigest: Data
        public let verificationCode: String
    }

    private let authority: CompanionChannelAuthority

    public init(authority: CompanionChannelAuthority) {
        self.authority = authority
    }

    public func prepare(
        transcript: CompanionPairingTranscript, bootstrap: SymmetricKey,
        privateKey: Curve25519.KeyAgreement.PrivateKey, role: CompanionPairingKeys.Role,
        peerProof: Data, nowMilliseconds: UInt64,
    ) throws -> PendingConfirmation {
        let keys = try CompanionPairingKeys.derive(
            transcript: transcript, bootstrap: bootstrap, privateKey: privateKey,
            role: role, peerProof: peerProof, nowMilliseconds: nowMilliseconds,
        )
        try authority.consume(transcript: transcript, role: role, keys: keys)
        return PendingConfirmation(
            pairID: transcript.pairID, transcriptDigest: Data(SHA256.hash(data: transcript.encoded())),
            verificationCode: keys.verificationCode,
        )
    }

    /// TCPPAIR2 preparation: the pending confirmation plus this attempt's in-memory confirmation keys.
    struct PreparedV2: Sendable {
        let pending: PendingConfirmation
        let localConfirmation: SymmetricKey
        let peerConfirmation: SymmetricKey
    }

    /// TCPPAIR2: the same durable one-time consumption, with keys from ephemeral agreement and
    /// committed nonces. The device key is checked by `consume` as identity, not used for agreement.
    func prepareV2(
        transcript: CompanionPairingTranscript, salt: Data, ephemeral: Curve25519.KeyAgreement.PrivateKey,
        peerEphemeral: Data, role: CompanionPairingKeys.Role, nowMilliseconds: UInt64,
    ) throws -> PreparedV2 {
        let keys = try CompanionPairingKeys.deriveV2(
            transcript: transcript, salt: salt, ephemeral: ephemeral, peerEphemeral: peerEphemeral,
            nowMilliseconds: nowMilliseconds,
        )
        try authority.consume(transcript: transcript, role: role, keys: keys.channel)
        let pending = PendingConfirmation(
            pairID: transcript.pairID, transcriptDigest: Data(SHA256.hash(data: transcript.encoded())),
            verificationCode: keys.channel.verificationCode,
        )
        let (local, peer) = role == .mac
            ? (keys.macConfirmation, keys.phoneConfirmation) : (keys.phoneConfirmation, keys.macConfirmation)
        return PreparedV2(pending: pending, localConfirmation: local, peerConfirmation: peer)
    }

    func confirmLocallyV2(_ prepared: PreparedV2, nowMilliseconds: UInt64) throws -> Data {
        try authority.confirmLocallyV2(
            pairID: prepared.pending.pairID, digest: prepared.pending.transcriptDigest,
            key: prepared.localConfirmation, nowMilliseconds: nowMilliseconds,
        )
    }

    func receivePeerConfirmationV2(_ proof: Data, for prepared: PreparedV2, nowMilliseconds: UInt64) throws {
        try authority.confirmPeerV2(
            pairID: prepared.pending.pairID, digest: prepared.pending.transcriptDigest, proof: proof,
            key: prepared.peerConfirmation, nowMilliseconds: nowMilliseconds,
        )
    }

    /// Call only for an explicit local confirmation of this exact displayed transcript/code.
    /// The returned MAC authenticates that role's confirmation, never a native command.
    public func confirmLocally(_ pending: PendingConfirmation, nowMilliseconds: UInt64) throws -> Data {
        try authority.confirmLocally(
            pairID: pending.pairID, digest: pending.transcriptDigest, nowMilliseconds: nowMilliseconds,
        )
    }

    public func receivePeerConfirmation(
        _ proof: Data, for pending: PendingConfirmation, nowMilliseconds: UInt64,
    ) throws {
        try authority.confirmPeer(
            pairID: pending.pairID, digest: pending.transcriptDigest,
            proof: proof, nowMilliseconds: nowMilliseconds,
        )
    }

    public func cancel(_ pending: PendingConfirmation) throws {
        try authority.revoke(pairID: pending.pairID)
    }
}
