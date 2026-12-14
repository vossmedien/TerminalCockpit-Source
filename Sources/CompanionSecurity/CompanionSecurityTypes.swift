import CryptoKit
import Foundation

public enum CompanionSecurityFailure: Error, Equatable, Sendable {
    case malformed, unsupportedVersion, oversized, wrongRoute, wrongPeer, wrongEpoch
    case expired, authenticationFailed, keyUnavailable, keyConflict, invalidKey
}

public enum CompanionSecureDirection: UInt8, Sendable, CaseIterable, Hashable {
    case macToPhone = 1
    case phoneToMac = 2
}

/// Constructed from the actual CloudKit record and an independently allowed content kind/zone.
/// This type does not decide which application kinds or zones are permitted.
public struct CompanionSecureRoute: Equatable, Sendable {
    public let kind: String
    public let itemID: String
    public let zoneName: String
    public let zoneOwner: String
    public let contentVersion: UInt16

    public init(kind: String, itemID: String, zoneName: String, zoneOwner: String, contentVersion: UInt16) throws {
        for value in [kind, itemID, zoneName, zoneOwner] {
            guard !value.isEmpty, value.utf8.count <= 512,
                  value == value.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { throw CompanionSecurityFailure.malformed }
        }
        guard contentVersion == 1 else { throw CompanionSecurityFailure.unsupportedVersion }
        self.kind = kind
        self.itemID = itemID
        self.zoneName = zoneName
        self.zoneOwner = zoneOwner
        self.contentVersion = contentVersion
    }

    public var recordName: String {
        "\(kind).\(itemID)"
    }

    public func validate(recordName: String) throws {
        guard recordName == self.recordName else { throw CompanionSecurityFailure.wrongRoute }
    }
}

/// Snapshot from the local confirmed-pair registry. Never construct it from received headers.
/// It grants decryption only; execution still requires fresh Root authorization and its ledger.
public struct CompanionSecurePeer: Sendable {
    public let pairID: UUID
    public let epoch: UInt64
    public let senderID: UUID
    public let recipientID: UUID
    public let direction: CompanionSecureDirection
    let key: SymmetricKey

    public init(
        pairID: UUID, epoch: UInt64, senderID: UUID, recipientID: UUID,
        direction: CompanionSecureDirection, key: SymmetricKey,
    ) throws {
        guard epoch > 0, senderID != recipientID, key.bitCount == 256 else {
            throw CompanionSecurityFailure.invalidKey
        }
        self.pairID = pairID
        self.epoch = epoch
        self.senderID = senderID
        self.recipientID = recipientID
        self.direction = direction
        self.key = key
    }
}

public struct CompanionAuthenticatedPayload: Sendable {
    public let header: CompanionSecureHeader
    public let bytes: Data
    /// SHA-256 binds the entire authenticated packet, not a prefix or display text.
    public let packetDigest: Data
    /// Stable across randomized re-encryption; journal integration must also bind intent/target IDs.
    public let payloadDigest: Data

    init(header: CompanionSecureHeader, bytes: Data, packet: Data) {
        self.header = header
        self.bytes = bytes
        packetDigest = Data(SHA256.hash(data: packet))
        payloadDigest = Data(SHA256.hash(data: bytes))
    }
}
