import CryptoKit
import Foundation

/// TCPPAIR2 (ADR 0036): pairing messages for an untrusted channel such as CloudKit. Nothing in
/// them is secret; the Mac's nonce is only committed in the offer and revealed after the join.
public enum CompanionPairingV2Message: Equatable, Sendable {
    case offer(Offer)
    case join(Join)
    case reveal(Reveal)
    case confirmation(pairID: UUID, digest: Data, sender: CompanionPairingKeys.Role, proof: Data)

    /// M1, Mac → channel. `commit` binds the Mac's identity and this attempt's ephemeral key to a
    /// nonce it keeps until M3.
    public struct Offer: Equatable, Sendable {
        public let pairID: UUID
        public let epoch: UInt64
        public let mac: CompanionPairingEndpoint
        public let macEphemeral: Data
        public let issuedAtMilliseconds: UInt64
        public let expiresAtMilliseconds: UInt64
        public let commit: Data
    }

    /// M2, iPhone → channel, bound to the exact offer it answers.
    public struct Join: Equatable, Sendable {
        public let pairID: UUID
        public let phone: CompanionPairingEndpoint
        public let phoneEphemeral: Data
        public let phoneNonce: Data
        public let offerDigest: Data
    }

    /// M3, Mac → channel, only after a join to its own offer.
    public struct Reveal: Equatable, Sendable {
        public let pairID: UUID
        public let macNonce: Data
        public let joinDigest: Data
    }

    static let tag = Data("TCPPAIR2".utf8)
    static let maximumBytes = 512

    public var pairID: UUID {
        switch self {
        case let .offer(offer): offer.pairID
        case let .join(join): join.pairID
        case let .reveal(reveal): reveal.pairID
        case let .confirmation(pairID, _, _, _): pairID
        }
    }

    public func encoded() throws -> Data {
        var writer = CompanionCanonicalWriter()
        writer.bytesAppend(Self.tag)
        switch self {
        case let .offer(offer):
            writer.integer(1, width: 1)
            writer.integer(2, width: 2)
            writer.uuid(offer.pairID)
            writer.integer(offer.epoch, width: 8)
            Self.endpoint(offer.mac, into: &writer)
            try Self.fixed(offer.macEphemeral, into: &writer)
            writer.integer(offer.issuedAtMilliseconds, width: 8)
            writer.integer(offer.expiresAtMilliseconds, width: 8)
            try Self.fixed(offer.commit, into: &writer)
        case let .join(join):
            writer.integer(2, width: 1)
            writer.integer(2, width: 2)
            writer.uuid(join.pairID)
            Self.endpoint(join.phone, into: &writer)
            try Self.fixed(join.phoneEphemeral, into: &writer)
            try Self.fixed(join.phoneNonce, into: &writer)
            try Self.fixed(join.offerDigest, into: &writer)
        case let .reveal(reveal):
            writer.integer(3, width: 1)
            writer.integer(2, width: 2)
            writer.uuid(reveal.pairID)
            try Self.fixed(reveal.macNonce, into: &writer)
            try Self.fixed(reveal.joinDigest, into: &writer)
        case let .confirmation(pairID, digest, sender, proof):
            writer.integer(4, width: 1)
            writer.integer(2, width: 2)
            writer.uuid(pairID)
            try Self.fixed(digest, into: &writer)
            writer.integer(UInt64(sender.rawValue), width: 1)
            try Self.fixed(proof, into: &writer)
        }
        return writer.bytes
    }

    public static func decode(_ bytes: Data) throws -> Self {
        guard bytes.count <= maximumBytes else { throw CompanionSecurityFailure.oversized }
        var reader = CompanionCanonicalReader(bytes: bytes)
        guard try reader.take(tag.count) == tag else { throw CompanionSecurityFailure.malformed }
        let type = try reader.integer(width: 1)
        guard try reader.integer(width: 2) == 2 else { throw CompanionSecurityFailure.unsupportedVersion }
        let result: Self = switch type {
        case 1: try .offer(.init(
                pairID: reader.uuid(), epoch: reader.integer(width: 8), mac: endpoint(&reader),
                macEphemeral: ephemeral(&reader), issuedAtMilliseconds: reader.integer(width: 8),
                expiresAtMilliseconds: reader.integer(width: 8),
                commit: reader.take(32),
            ))
        case 2: try .join(.init(
                pairID: reader.uuid(), phone: endpoint(&reader), phoneEphemeral: ephemeral(&reader),
                phoneNonce: reader.take(32),
                offerDigest: reader.take(32),
            ))
        case 3: try .reveal(.init(pairID: reader.uuid(), macNonce: reader.take(32), joinDigest: reader.take(32)))
        case 4: try confirmation(&reader)
        default: throw CompanionSecurityFailure.malformed
        }
        guard reader.remaining == 0 else { throw CompanionSecurityFailure.malformed }
        return result
    }

    private static func confirmation(_ reader: inout CompanionCanonicalReader) throws -> Self {
        let pairID = try reader.uuid()
        let digest = try reader.take(32)
        guard let sender = try CompanionPairingKeys.Role(rawValue: UInt8(reader.integer(width: 1))) else {
            throw CompanionSecurityFailure.malformed
        }
        return try .confirmation(pairID: pairID, digest: digest, sender: sender, proof: reader.take(32))
    }

    private static func endpoint(_ value: CompanionPairingEndpoint, into writer: inout CompanionCanonicalWriter) {
        writer.uuid(value.installationID)
        writer.bytesAppend(value.agreementPublicKey)
    }

    private static func endpoint(_ reader: inout CompanionCanonicalReader) throws -> CompanionPairingEndpoint {
        try .init(installationID: reader.uuid(), agreementPublicKey: reader.take(32))
    }

    /// A 32-byte value that must be a valid Curve25519 public key.
    private static func ephemeral(_ reader: inout CompanionCanonicalReader) throws -> Data {
        let key = try reader.take(32)
        _ = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: key)
        return key
    }

    private static func fixed(_ bytes: Data, into writer: inout CompanionCanonicalWriter) throws {
        guard bytes.count == 32 else { throw CompanionSecurityFailure.malformed }
        writer.bytesAppend(bytes)
    }
}

/// Refusals that keep an attempt open: a foreign or unopenable message is dropped, not fatal, so a
/// channel writer cannot end or lock out a user's pairing. `paused` reports the attempt limit.
public enum CompanionPairingV2Failure: Error, Equatable, Sendable {
    case foreignMessage, attemptOpen, paused(until: Date)
}

/// The commitment and transcript binding of TCPPAIR2; CryptoKit SHA-256 only.
enum CompanionPairingV2 {
    static func commit(
        pairID: UUID, mac: CompanionPairingEndpoint, macEphemeral: Data, macNonce: Data,
    ) -> Data {
        var writer = CompanionCanonicalWriter()
        writer.bytesAppend(Data("TCPPAIR2.commit".utf8))
        writer.uuid(pairID)
        writer.uuid(mac.installationID)
        writer.bytesAppend(mac.agreementPublicKey)
        writer.bytesAppend(macEphemeral)
        writer.bytesAppend(macNonce)
        return Data(SHA256.hash(data: writer.bytes))
    }

    static func digest(_ message: CompanionPairingV2Message) throws -> Data {
        try Data(SHA256.hash(data: message.encoded()))
    }

    /// The existing transcript, whose 32-byte challenge binds M1, M2 and the revealed nonce, so the
    /// registry consumes each completed exchange once and the keys cover every exchanged byte.
    static func transcript(
        offer: CompanionPairingV2Message.Offer, join: CompanionPairingV2Message.Join, macNonce: Data,
    ) throws -> CompanionPairingTranscript {
        var writer = CompanionCanonicalWriter()
        writer.bytesAppend(Data("TCPPAIR2.transcript".utf8))
        try writer.bytesAppend(CompanionPairingV2Message.offer(offer).encoded())
        try writer.bytesAppend(CompanionPairingV2Message.join(join).encoded())
        writer.bytesAppend(macNonce)
        return try .init(
            pairID: offer.pairID, epoch: offer.epoch, mac: offer.mac, phone: join.phone,
            challenge: Data(SHA256.hash(data: writer.bytes)),
            issuedAtMilliseconds: offer.issuedAtMilliseconds, expiresAtMilliseconds: offer.expiresAtMilliseconds,
        )
    }

    static func salt(macNonce: Data, phoneNonce: Data) -> Data {
        Data(SHA256.hash(data: Data("TCPPAIR2.salt".utf8) + macNonce + phoneNonce))
    }

    static func nonce() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    static func validate(_ offer: CompanionPairingV2Message.Offer, now: UInt64) throws {
        let future = offer.issuedAtMilliseconds > now ? offer.issuedAtMilliseconds - now : 0
        guard future <= 60000, now <= offer.expiresAtMilliseconds else { throw CompanionSecurityFailure.expired }
    }

    /// A peer ephemeral key that yields no shared secret (e.g. a low-order point) is a foreign message.
    static func agrees(_ ephemeral: Curve25519.KeyAgreement.PrivateKey, with peer: Data) -> Bool {
        guard let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer) else { return false }
        return (try? ephemeral.sharedSecretFromKeyAgreement(with: key)) != nil
    }

    static func date(_ milliseconds: UInt64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1000)
    }
}
