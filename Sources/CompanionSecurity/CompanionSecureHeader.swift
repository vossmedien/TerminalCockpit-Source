import Foundation

public struct CompanionSecureHeader: Equatable, Sendable {
    public static let protocolVersion: UInt16 = 1
    public let pairID: UUID
    public let epoch: UInt64
    public let senderID: UUID
    public let recipientID: UUID
    public let direction: CompanionSecureDirection
    public let route: CompanionSecureRoute
    public let requestID: UUID?
    public let issuedAtMilliseconds: UInt64
    public let expiresAtMilliseconds: UInt64
    public let updatedAtMilliseconds: UInt64

    public init(
        peer: CompanionSecurePeer, route: CompanionSecureRoute, requestID: UUID?,
        issuedAtMilliseconds: UInt64, expiresAtMilliseconds: UInt64, updatedAtMilliseconds: UInt64,
    ) throws {
        guard issuedAtMilliseconds <= expiresAtMilliseconds else { throw CompanionSecurityFailure.malformed }
        pairID = peer.pairID
        epoch = peer.epoch
        senderID = peer.senderID
        recipientID = peer.recipientID
        direction = peer.direction
        self.route = route
        self.requestID = requestID
        self.issuedAtMilliseconds = issuedAtMilliseconds
        self.expiresAtMilliseconds = expiresAtMilliseconds
        self.updatedAtMilliseconds = updatedAtMilliseconds
    }

    func encoded() -> Data {
        var writer = CompanionCanonicalWriter()
        writer.integer(UInt64(Self.protocolVersion), width: 2)
        writer.uuid(pairID)
        writer.integer(epoch, width: 8)
        writer.uuid(senderID)
        writer.uuid(recipientID)
        writer.integer(UInt64(direction.rawValue), width: 1)
        writer.integer(UInt64(route.contentVersion), width: 2)
        for value in [route.kind, route.itemID, route.zoneName, route.zoneOwner] {
            writer.string(value)
        }
        writer.integer(requestID == nil ? 0 : 1, width: 1)
        if let requestID {
            writer.uuid(requestID)
        }
        writer.integer(issuedAtMilliseconds, width: 8)
        writer.integer(expiresAtMilliseconds, width: 8)
        writer.integer(updatedAtMilliseconds, width: 8)
        return writer.bytes
    }

    static func decode(_ bytes: Data) throws -> Self {
        var reader = CompanionCanonicalReader(bytes: bytes)
        guard try reader.integer(width: 2) == UInt64(protocolVersion) else {
            throw CompanionSecurityFailure.unsupportedVersion
        }
        let header = try Self(reader: &reader)
        guard reader.remaining == 0, header.epoch > 0, header.senderID != header.recipientID,
              header.issuedAtMilliseconds <= header.expiresAtMilliseconds else {
            throw CompanionSecurityFailure.malformed
        }
        return header
    }

    private init(reader: inout CompanionCanonicalReader) throws {
        pairID = try reader.uuid()
        epoch = try reader.integer(width: 8)
        senderID = try reader.uuid()
        recipientID = try reader.uuid()
        guard let direction = try CompanionSecureDirection(rawValue: UInt8(reader.integer(width: 1))) else {
            throw CompanionSecurityFailure.malformed
        }
        self.direction = direction
        let version = try UInt16(reader.integer(width: 2))
        route = try CompanionSecureRoute(
            kind: reader.string(), itemID: reader.string(), zoneName: reader.string(),
            zoneOwner: reader.string(), contentVersion: version,
        )
        let marker = try reader.integer(width: 1)
        guard marker <= 1 else { throw CompanionSecurityFailure.malformed }
        requestID = marker == 1 ? try reader.uuid() : nil
        issuedAtMilliseconds = try reader.integer(width: 8)
        expiresAtMilliseconds = try reader.integer(width: 8)
        updatedAtMilliseconds = try reader.integer(width: 8)
    }
}
