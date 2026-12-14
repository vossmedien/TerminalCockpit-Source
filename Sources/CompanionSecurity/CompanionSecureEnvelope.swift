import CryptoKit
import Foundation

/// Binary framing is bounded before parsing; only authenticated bytes reach a content decoder.
/// No legacy/plaintext fallback and no command dispatch/retry are provided here.
public enum CompanionSecureEnvelope {
    public static let maximumPacketBytes = 900_000
    public static let maximumHeaderBytes = 2304
    private static let magic = Data("TCPSEC01".utf8)
    private static let combinedOverhead = 28 // CryptoKit's 12-byte random nonce and 16-byte tag.

    public static func seal(
        _ payload: Data, header: CompanionSecureHeader, peer: CompanionSecurePeer,
    ) throws -> Data {
        try validatePeer(header, peer: peer)
        let encoded = header.encoded()
        guard encoded.count <= maximumHeaderBytes,
              payload.count <= maximumPacketBytes - magic.count - 4 - encoded.count - combinedOverhead else {
            throw CompanionSecurityFailure.oversized
        }
        var writer = CompanionCanonicalWriter()
        writer.integer(UInt64(encoded.count), width: 4)
        let authenticated = magic + writer.bytes + encoded
        let box = try AES.GCM.seal(payload, using: peer.key, authenticating: authenticated)
        guard let combined = box.combined else { throw CompanionSecurityFailure.authenticationFailed }
        return authenticated + combined
    }

    /// `peer` and permitted route are local registry/transport facts, not incoming assertions.
    /// `maximumValidityMilliseconds` must use the content's own retention, e.g. 300000 for commands.
    public static func open(
        _ packet: Data, peer: CompanionSecurePeer, expectedRoute: CompanionSecureRoute,
        expectedUpdatedAtMilliseconds: UInt64, nowMilliseconds: UInt64, maximumValidityMilliseconds: UInt64,
    ) throws -> CompanionAuthenticatedPayload {
        guard packet.count <= maximumPacketBytes else { throw CompanionSecurityFailure.oversized }
        var reader = CompanionCanonicalReader(bytes: packet)
        guard try reader.take(magic.count) == magic else { throw CompanionSecurityFailure.unsupportedVersion }
        let length = try Int(reader.integer(width: 4))
        guard length <= maximumHeaderBytes, reader.remaining >= combinedOverhead,
              length <= reader.remaining - combinedOverhead else { throw CompanionSecurityFailure.malformed }
        let header = try CompanionSecureHeader.decode(reader.take(length))
        try validatePeer(header, peer: peer)
        guard header.route == expectedRoute, header.updatedAtMilliseconds == expectedUpdatedAtMilliseconds else {
            throw CompanionSecurityFailure.wrongRoute
        }
        try validateTime(header, now: nowMilliseconds, maximumValidity: maximumValidityMilliseconds)
        let authenticated = packet.subdata(in: packet.startIndex ..< packet.startIndex + reader.offset)
        let combined = try reader.take(reader.remaining)
        let payload: Data
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            payload = try AES.GCM.open(box, using: peer.key, authenticating: authenticated)
        } catch { throw CompanionSecurityFailure.authenticationFailed }
        return CompanionAuthenticatedPayload(header: header, bytes: payload, packet: packet)
    }

    private static func validatePeer(_ header: CompanionSecureHeader, peer: CompanionSecurePeer) throws {
        guard header.pairID == peer.pairID, header.senderID == peer.senderID,
              header.recipientID == peer.recipientID, header.direction == peer.direction else {
            throw CompanionSecurityFailure.wrongPeer
        }
        guard header.epoch == peer.epoch else { throw CompanionSecurityFailure.wrongEpoch }
    }

    private static func validateTime(_ header: CompanionSecureHeader, now: UInt64, maximumValidity: UInt64) throws {
        // Avoid wrapping now+futureTolerance, including deliberately extreme untrusted timestamps.
        let future = header.issuedAtMilliseconds > now ? header.issuedAtMilliseconds - now : 0
        guard future <= 60000, now <= header.expiresAtMilliseconds,
              header.expiresAtMilliseconds - header.issuedAtMilliseconds <= maximumValidity else {
            throw CompanionSecurityFailure.expired
        }
    }
}
