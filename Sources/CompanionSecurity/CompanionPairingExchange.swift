import CryptoKit
import Foundation

/// QR/copy-paste payloads only; no Cloud record, command, access level or execution authority.
public enum CompanionPairingExchange: Sendable {
    case offer(CompanionPairingOffer)
    case join(CompanionPairingTranscript, proof: Data)
    case prepared(pairID: UUID, digest: Data, proof: Data)
    case confirmation(pairID: UUID, digest: Data, sender: CompanionPairingKeys.Role, proof: Data)

    private static let prefix = "cockpit-pair-v1:"

    public func encoded() throws -> String {
        var writer = CompanionCanonicalWriter()
        writer.integer(1, width: 2)
        switch self {
        case let .offer(offer):
            writer.integer(1, width: 1)
            writer.uuid(offer.pairID)
            writer.integer(offer.epoch, width: 8)
            Self.endpoint(offer.mac, into: &writer)
            writer.bytesAppend(offer.challenge)
            writer.integer(offer.issuedAtMilliseconds, width: 8)
            writer.integer(offer.expiresAtMilliseconds, width: 8)
            writer.bytesAppend(offer.bootstrap.withUnsafeBytes { Data($0) })
        case let .join(transcript, proof):
            writer.integer(2, width: 1)
            writer.bytesAppend(transcript.encoded())
            try Self.proof(proof, into: &writer)
        case let .prepared(pairID, digest, proof):
            writer.integer(3, width: 1)
            try Self.binding(pairID, digest: digest, into: &writer)
            try Self.proof(proof, into: &writer)
        case let .confirmation(pairID, digest, sender, proof):
            writer.integer(4, width: 1)
            try Self.binding(pairID, digest: digest, into: &writer)
            writer.integer(UInt64(sender.rawValue), width: 1)
            try Self.proof(proof, into: &writer)
        }
        return Self.prefix + writer.bytes.base64EncodedString()
    }

    public static func decode(_ text: String) throws -> Self {
        guard text.utf8.count <= 1024, text.hasPrefix(prefix) else { throw CompanionSecurityFailure.oversized }
        let encoded = String(text.dropFirst(prefix.count))
        guard let bytes = Data(base64Encoded: encoded), bytes.count <= 512,
              bytes.base64EncodedString() == encoded else { throw CompanionSecurityFailure.malformed }
        var reader = CompanionCanonicalReader(bytes: bytes)
        guard try reader.integer(width: 2) == 1 else { throw CompanionSecurityFailure.unsupportedVersion }
        let result: Self
        switch try reader.integer(width: 1) {
        case 1:
            result = try .offer(.init(
                pairID: reader.uuid(), epoch: reader.integer(width: 8), mac: endpoint(&reader),
                challenge: reader.take(32), issuedAtMilliseconds: reader.integer(width: 8),
                expiresAtMilliseconds: reader.integer(width: 8), bootstrap: SymmetricKey(data: reader.take(32)),
            ))
        case 2:
            result = try .join(transcript(&reader), proof: reader.take(32))
        case 3:
            result = try .prepared(pairID: reader.uuid(), digest: reader.take(32), proof: reader.take(32))
        case 4:
            let pairID = try reader.uuid()
            let digest = try reader.take(32)
            guard let sender = try CompanionPairingKeys.Role(rawValue: UInt8(reader.integer(width: 1))) else {
                throw CompanionSecurityFailure.malformed
            }
            result = try .confirmation(pairID: pairID, digest: digest, sender: sender, proof: reader.take(32))
        default: throw CompanionSecurityFailure.malformed
        }
        guard reader.remaining == 0 else { throw CompanionSecurityFailure.malformed }
        return result
    }

    private static func endpoint(_ value: CompanionPairingEndpoint, into writer: inout CompanionCanonicalWriter) {
        writer.uuid(value.installationID)
        writer.bytesAppend(value.agreementPublicKey)
    }

    private static func endpoint(_ reader: inout CompanionCanonicalReader) throws -> CompanionPairingEndpoint {
        try .init(installationID: reader.uuid(), agreementPublicKey: reader.take(32))
    }

    private static func transcript(_ reader: inout CompanionCanonicalReader) throws -> CompanionPairingTranscript {
        guard try reader.take(8) == Data("TCPPAIR1".utf8), try reader.integer(width: 2) == 1 else {
            throw CompanionSecurityFailure.unsupportedVersion
        }
        return try .init(
            pairID: reader.uuid(), epoch: reader.integer(width: 8), mac: endpoint(&reader), phone: endpoint(&reader),
            challenge: reader.take(32), issuedAtMilliseconds: reader.integer(width: 8),
            expiresAtMilliseconds: reader.integer(width: 8),
        )
    }

    private static func binding(_ pairID: UUID, digest: Data, into writer: inout CompanionCanonicalWriter) throws {
        writer.uuid(pairID)
        try proof(digest, into: &writer)
    }

    private static func proof(_ bytes: Data, into writer: inout CompanionCanonicalWriter) throws {
        guard bytes.count == 32 else { throw CompanionSecurityFailure.malformed }
        writer.bytesAppend(bytes)
    }
}
