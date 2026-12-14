import CryptoKit
import Foundation

/// A synchronous, fail-closed local key port. Composition runs Keychain calls off the UI actor.
/// Missing does not mean unlocked; implementations throw when access is unavailable.
public protocol CompanionDeviceSecretStoring: Sendable {
    func read(_ slot: CompanionDeviceSecretSlot) throws -> Data?
    /// Add-only: never replaces a key under a still-live identity/epoch.
    func insert(_ data: Data, in slot: CompanionDeviceSecretSlot) throws
    func remove(_ slot: CompanionDeviceSecretSlot) throws
}

public enum CompanionDeviceSecretSlot: Hashable, Sendable {
    case installationID
    case agreementPrivateKey
    case channelKey(pairID: UUID, epoch: UInt64, direction: CompanionSecureDirection)

    var account: String {
        switch self {
        case .installationID: "installation-id.v1"
        case .agreementPrivateKey: "agreement-private.v1"
        case let .channelKey(pairID, epoch, direction):
            "channel.v1.\(pairID.uuidString).\(epoch).\(direction.rawValue)"
        }
    }

    func validate(_ data: Data) throws {
        let expected: Int
        switch self {
        case .installationID: expected = 16
        case .agreementPrivateKey: expected = 32
        case let .channelKey(_, epoch, _):
            guard epoch > 0 else { throw CompanionSecurityFailure.invalidKey }
            expected = 32
        }
        guard data.count == expected else { throw CompanionSecurityFailure.invalidKey }
    }
}

/// Identity creation is explicit; reading a lost identity never silently creates a replacement.
public enum CompanionDeviceIdentity {
    public static func read(from store: any CompanionDeviceSecretStoring) throws -> UUID? {
        guard let bytes = try store.read(.installationID) else { return nil }
        try CompanionDeviceSecretSlot.installationID.validate(bytes)
        var reader = CompanionCanonicalReader(bytes: bytes)
        return try reader.uuid()
    }

    public static func create(in store: any CompanionDeviceSecretStoring) throws -> UUID {
        if let existing = try read(from: store) {
            return existing
        }
        var writer = CompanionCanonicalWriter()
        writer.uuid(UUID())
        do { try store.insert(writer.bytes, in: .installationID) }
        catch CompanionSecurityFailure.keyConflict {
            // Another local creator won the atomic add. Adopt only the actual stored identity.
            guard let existing = try read(from: store) else { throw CompanionSecurityFailure.keyUnavailable }
            return existing
        }
        guard let identity = try read(from: store) else { throw CompanionSecurityFailure.keyUnavailable }
        return identity
    }

    /// Fresh-only binding to an already durable marker. Never generates, overwrites or adopts an identity.
    /// Composition must first prove absence of every secret in this installation's namespace.
    public static func create(installationID: UUID, in store: any CompanionDeviceSecretStoring) throws -> UUID {
        guard try read(from: store) == nil, try store.read(.agreementPrivateKey) == nil else {
            throw CompanionSecurityFailure.keyConflict
        }
        var writer = CompanionCanonicalWriter()
        writer.uuid(installationID)
        try store.insert(writer.bytes, in: .installationID)
        guard let stored = try read(from: store) else { throw CompanionSecurityFailure.keyUnavailable }
        guard stored == installationID else { throw CompanionSecurityFailure.keyConflict }
        return stored
    }

    public static func agreementKey(from store: any CompanionDeviceSecretStoring) throws
        -> Curve25519.KeyAgreement.PrivateKey? {
        guard let bytes = try store.read(.agreementPrivateKey) else { return nil }
        try CompanionDeviceSecretSlot.agreementPrivateKey.validate(bytes)
        return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes)
    }

    public static func createAgreementKey(in store: any CompanionDeviceSecretStoring) throws
        -> Curve25519.KeyAgreement.PrivateKey {
        if let existing = try agreementKey(from: store) {
            return existing
        }
        let key = Curve25519.KeyAgreement.PrivateKey()
        do { try store.insert(key.rawRepresentation, in: .agreementPrivateKey) }
        catch CompanionSecurityFailure.keyConflict {
            guard let existing = try agreementKey(from: store) else { throw CompanionSecurityFailure.keyUnavailable }
            return existing
        }
        guard let stored = try agreementKey(from: store) else { throw CompanionSecurityFailure.keyUnavailable }
        return stored
    }

    public static func channelKey(
        from store: any CompanionDeviceSecretStoring, pairID: UUID, epoch: UInt64,
        direction: CompanionSecureDirection,
    ) throws -> SymmetricKey {
        let slot = CompanionDeviceSecretSlot.channelKey(pairID: pairID, epoch: epoch, direction: direction)
        guard let bytes = try store.read(slot) else { throw CompanionSecurityFailure.keyUnavailable }
        try slot.validate(bytes)
        return SymmetricKey(data: bytes)
    }
}
