import CryptoKit
import Foundation

/// Cryptographic preparation only. The pairing controller must durably consume the bootstrap once,
/// obtain explicit local confirmation, and persist the registry/keys before enabling a channel.
public enum CompanionPairingKeys {
    public enum Role: UInt8, Sendable {
        case mac = 1
        case phone = 2
    }

    public struct PendingKeys: Sendable {
        public let macToPhone: SymmetricKey
        public let phoneToMac: SymmetricKey
        public let verificationCode: String
    }

    public static func proof(
        transcript: CompanionPairingTranscript, bootstrap: SymmetricKey, role: Role,
    ) throws -> Data {
        guard bootstrap.bitCount == 256 else { throw CompanionSecurityFailure.invalidKey }
        return Data(HMAC<SHA256>.authenticationCode(for: proofBytes(transcript, role: role), using: bootstrap))
    }

    public static func derive(
        transcript: CompanionPairingTranscript, bootstrap: SymmetricKey,
        privateKey: Curve25519.KeyAgreement.PrivateKey, role: Role, peerProof: Data, nowMilliseconds: UInt64,
    ) throws -> PendingKeys {
        try transcript.validate(nowMilliseconds: nowMilliseconds)
        guard bootstrap.bitCount == 256 else { throw CompanionSecurityFailure.invalidKey }
        let peerRole: Role = role == .mac ? .phone : .mac
        guard HMAC<SHA256>.isValidAuthenticationCode(
            peerProof, authenticating: proofBytes(transcript, role: peerRole), using: bootstrap,
        ) else { throw CompanionSecurityFailure.authenticationFailed }
        let local = role == .mac ? transcript.mac : transcript.phone
        let remote = role == .mac ? transcript.phone : transcript.mac
        guard privateKey.publicKey.rawRepresentation == local.agreementPublicKey else {
            throw CompanionSecurityFailure.invalidKey
        }
        let publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remote.agreementPublicKey)
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
        let salt = bootstrap.withUnsafeBytes { Data($0) } + transcript.challenge
        let bound = Data(SHA256.hash(data: transcript.encoded()))
        let macToPhone = derive(secret, salt: salt, bound: bound, direction: .macToPhone)
        let phoneToMac = derive(secret, salt: salt, bound: bound, direction: .phoneToMac)
        let code = HMAC<SHA256>.authenticationCode(
            for: Data("TCPPAIR1.verify".utf8) + bound, using: macToPhone,
        ).prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } % 1_000_000
        return PendingKeys(
            macToPhone: macToPhone, phoneToMac: phoneToMac,
            verificationCode: String(format: "%06u", code),
        )
    }

    /// TCPPAIR2 key set: channel keys for content, a code key and one confirmation key per role.
    struct PendingKeysV2: Sendable {
        let channel: PendingKeys
        let macConfirmation: SymmetricKey
        let phoneConfirmation: SymmetricKey
    }

    /// TCPPAIR2 (ADR 0036): no bootstrap secret. The shared secret comes from per-attempt ephemeral
    /// keys (forward secrecy); device keys only identify and bind. Authenticity comes from the
    /// committed nonces and the users' explicit comparison of the code on both devices.
    static func deriveV2(
        transcript: CompanionPairingTranscript, salt: Data,
        ephemeral: Curve25519.KeyAgreement.PrivateKey, peerEphemeral: Data, nowMilliseconds: UInt64,
    ) throws -> PendingKeysV2 {
        try transcript.validate(nowMilliseconds: nowMilliseconds)
        guard salt.count == 32, peerEphemeral.count == 32 else { throw CompanionSecurityFailure.malformed }
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerEphemeral)
        let secret = try ephemeral.sharedSecretFromKeyAgreement(with: peer)
        let bound = Data(SHA256.hash(data: Data("TCPPAIR2.bound".utf8) + transcript.encoded()))
        func key(_ label: String, _ suffix: Data = Data()) -> SymmetricKey {
            secret.hkdfDerivedSymmetricKey(
                using: SHA256.self, salt: salt, sharedInfo: Data(label.utf8) + bound + suffix, outputByteCount: 32,
            )
        }
        let sas = key("TCPPAIR2.sas")
        let code = HMAC<SHA256>.authenticationCode(for: Data("TCPPAIR2.verify".utf8) + bound, using: sas)
            .prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } % 1_000_000
        return PendingKeysV2(
            channel: PendingKeys(
                macToPhone: key("TCPPAIR2.channel", Data([CompanionSecureDirection.macToPhone.rawValue])),
                phoneToMac: key("TCPPAIR2.channel", Data([CompanionSecureDirection.phoneToMac.rawValue])),
                verificationCode: String(format: "%06u", code),
            ),
            macConfirmation: key("TCPPAIR2.confirm", Data([Role.mac.rawValue])),
            phoneConfirmation: key("TCPPAIR2.confirm", Data([Role.phone.rawValue])),
        )
    }

    private static func proofBytes(_ transcript: CompanionPairingTranscript, role: Role) -> Data {
        Data("TCPPAIR1.proof".utf8) + Data([role.rawValue]) + transcript.encoded()
    }

    private static func derive(
        _ secret: SharedSecret, salt: Data, bound: Data, direction: CompanionSecureDirection,
    ) -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: salt,
            sharedInfo: Data("TCPPAIR1.channel".utf8) + bound + Data([direction.rawValue]), outputByteCount: 32,
        )
    }
}
