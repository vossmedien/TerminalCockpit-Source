import CryptoKit
import Foundation

/// Trusted NSE is the same phone recipient. This API is read-only, not an alert-only cryptographic key.
/// Material is written only to the explicitly shared Keychain; files contain public registry state only.
public struct CompanionNotificationReadCapability: Sendable {
    struct Material: Sendable {
        let installationID: UUID
        let generation: UInt64
        let peer: CompanionSecurePeer

        init(grant: CompanionChannelGrant) throws {
            guard grant.peer.direction == .macToPhone, grant.installationID == grant.peer.recipientID else {
                throw CompanionSecurityFailure.wrongPeer
            }
            installationID = grant.installationID
            generation = grant.generation
            peer = grant.peer
        }

        init(_ bytes: Data) throws {
            guard bytes.count == 113 else { throw CompanionSecurityFailure.malformed }
            var reader = CompanionCanonicalReader(bytes: bytes)
            guard try reader.integer(width: 1) == 1 else { throw CompanionSecurityFailure.unsupportedVersion }
            installationID = try reader.uuid()
            generation = try reader.integer(width: 8)
            let pairID = try reader.uuid()
            let epoch = try reader.integer(width: 8)
            let sender = try reader.uuid()
            let recipient = try reader.uuid()
            peer = try .init(
                pairID: pairID, epoch: epoch, senderID: sender, recipientID: recipient,
                direction: .macToPhone, key: SymmetricKey(data: reader.take(32)),
            )
            guard generation > 0, installationID == recipient else { throw CompanionSecurityFailure.wrongPeer }
        }

        func encoded() -> Data {
            var writer = CompanionCanonicalWriter()
            writer.integer(1, width: 1)
            writer.uuid(installationID)
            writer.integer(generation, width: 8)
            writer.uuid(peer.pairID)
            writer.integer(peer.epoch, width: 8)
            writer.uuid(peer.senderID)
            writer.uuid(peer.recipientID)
            writer.bytesAppend(peer.key.withUnsafeBytes { Data($0) })
            return writer.bytes
        }

        func validateSuccessor(of previous: Self) throws {
            guard installationID == previous.installationID, generation >= previous.generation,
                  generation != previous.generation || encoded() == previous.encoded() else {
                throw CompanionSecurityFailure.keyConflict
            }
            if peer.pairID == previous.peer.pairID {
                guard peer.epoch == previous.peer.epoch, peer.senderID == previous.peer.senderID,
                      peer.recipientID == previous.peer.recipientID,
                      peer.key.withUnsafeBytes({ Data($0) }) == previous.peer.key.withUnsafeBytes({ Data($0) }) else {
                    throw CompanionSecurityFailure.keyConflict
                }
            }
        }
    }

    private let material: Material
    private let marker: CompanionInstallationMarker
    private let store: any CompanionPairRegistryStoring
    private let read: @Sendable () throws -> Data?

    /// Capture one existing published authority, never select/rebind from a packet or a successor pair.
    public init(
        marker: CompanionInstallationMarker, store: any CompanionPairRegistryStoring,
        read: @escaping @Sendable () throws -> Data?,
    ) throws {
        let material: Material = try marker.withExclusiveBootstrap {
            guard let bytes = try read() else { throw CompanionSecurityFailure.keyUnavailable }
            return try Material(bytes)
        }
        self.material = material
        self.marker = marker
        self.store = store
        self.read = read
        try validate()
    }

    /// Recheck after fetch and immediately before claim; withCurrent holds the same bootstrap lock at effects.
    public func validate() throws {
        try withCurrent {}
    }

    public func withCurrent<Result>(_ operation: () throws -> Result) throws -> Result {
        try marker.withExclusiveBootstrap {
            try validateLocked()
            let result = try operation()
            try validateLocked()
            return result
        }
    }

    private func validateLocked() throws {
        guard try marker.read() == material.installationID,
              let registry = try store.read() else { throw CompanionPairingFailure.installationMismatch }
        try registry.validate()
        guard registry.installationID == material.installationID,
              registry.generation == material.generation,
              let pair = registry.pairs.first(where: { $0.pairID == material.peer.pairID }),
              pair.status == .active, pair.localConfirmed, pair.peerConfirmed, pair.localRole == 2,
              pair.epoch == material.peer.epoch, pair.macID == material.peer.senderID,
              pair.phoneID == material.peer.recipientID,
              registry.pairs.filter({ $0.localRole == 2 && $0.status == .active }).count == 1 else {
            throw CompanionPairingFailure.revoked
        }
        guard let bytes = try read(), bytes == material.encoded() else {
            throw CompanionSecurityFailure.keyUnavailable
        }
    }

    public func open(
        _ packet: Data, expectedRoute: CompanionSecureRoute, expectedUpdatedAtMilliseconds: UInt64,
        nowMilliseconds: UInt64, maximumValidityMilliseconds: UInt64,
    ) throws -> CompanionAuthenticatedPayload {
        try withCurrent {
            try CompanionSecureEnvelope.open(
                packet, peer: material.peer, expectedRoute: expectedRoute,
                expectedUpdatedAtMilliseconds: expectedUpdatedAtMilliseconds,
                nowMilliseconds: nowMilliseconds, maximumValidityMilliseconds: maximumValidityMilliseconds,
            )
        }
    }

    public var generation: UInt64 {
        material.generation
    }
}

public extension CompanionChannelAuthority {
    /// Call inside the installation bootstrap lock. Only the mutually confirmed current phone pair publishes.
    /// A failed/stale publication is never authority; readers recheck durable registry and marker each time.
    func publishNotificationReadCapability(pairID: UUID, write: @Sendable (Data) throws -> Void) throws {
        let registry = try snapshot()
        guard let pair = registry.pairs.first(where: { $0.pairID == pairID }), pair.localRole == 2,
              pair.localConfirmed, pair.peerConfirmed, pair.status == .active,
              registry.pairs.filter({ $0.localRole == 2 && $0.status == .active }).count == 1 else {
            throw CompanionPairingFailure.pairingRequired
        }
        let grant = try grant(pairID: pairID, direction: .macToPhone)
        guard grant.generation == registry.generation else { throw CompanionPairingFailure.revoked }
        try validate(grant)
        try write(CompanionNotificationReadCapability.Material(grant: grant).encoded())
        try validate(grant)
    }
}
