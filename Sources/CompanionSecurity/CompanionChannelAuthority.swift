import CryptoKit
import Foundation
import Synchronization

/// A grant must be revalidated immediately before effects; the peer snapshot alone grants no work.
public struct CompanionChannelGrant: Sendable {
    public let peer: CompanionSecurePeer
    public let generation: UInt64
    let installationID: UUID
}

/// One synchronous serialization point, compatible with the transport's synchronous codec port.
/// Mutex protects all registry state; there are no awaits or unchecked Sendable conformance.
public final class CompanionChannelAuthority: Sendable {
    /// Module-internal only for the TCPPAIR2 confirmations in CompanionChannelAuthority+V2.swift.
    struct State {
        var registry: CompanionPairRegistry
        var persistedGeneration: UInt64?
        var failed = false
    }

    let state: Mutex<State>
    private let store: any CompanionPairRegistryStoring
    let secrets: any CompanionDeviceSecretStoring
    private let marker: any CompanionInstallationMarking

    public init(
        store: any CompanionPairRegistryStoring, secrets: any CompanionDeviceSecretStoring,
        marker: any CompanionInstallationMarking,
    ) throws {
        guard let identity = try marker.read(), try CompanionDeviceIdentity.read(from: secrets) == identity else {
            throw CompanionPairingFailure.installationMismatch
        }
        let saved = try store.read()
        let registry = saved ?? CompanionPairRegistry(installationID: identity)
        try registry.validate()
        guard registry.installationID == identity else { throw CompanionPairingFailure.installationMismatch }
        self.store = store
        self.secrets = secrets
        self.marker = marker
        state = Mutex(State(registry: registry, persistedGeneration: saved?.generation))
    }

    private func requireInstallation(_ current: State) throws {
        let persisted = try store.read()
        guard !current.failed, try marker.read() == current.registry.installationID,
              try CompanionDeviceIdentity.read(from: secrets) == current.registry.installationID,
              persisted?.generation == current.persistedGeneration,
              persisted.map({ $0 == current.registry }) ?? (current.persistedGeneration == nil) else {
            throw CompanionPairingFailure.installationMismatch
        }
    }

    func consume(
        transcript: CompanionPairingTranscript, role: CompanionPairingKeys.Role,
        keys: CompanionPairingKeys.PendingKeys,
    ) throws {
        try state.withLock { current in
            try requireInstallation(current)
            let localID = role == .mac ? transcript.mac.installationID : transcript.phone.installationID
            let challenge = Data(SHA256.hash(data: transcript.challenge))
            guard localID == current.registry.installationID else { throw CompanionPairingFailure.installationMismatch }
            let localPublic = role == .mac ? transcript.mac.agreementPublicKey : transcript.phone.agreementPublicKey
            guard try CompanionDeviceIdentity.agreementKey(from: secrets)?.publicKey.rawRepresentation == localPublic
            else {
                throw CompanionSecurityFailure.invalidKey
            }
            // Compact on a copy, so a refused consumption leaves the loaded registry untouched.
            var registry = current.registry
            let compacted = try registry.compact(nowMilliseconds: transcript.issuedAtMilliseconds)
            guard registry.pairs.count < 128, !registry.hasUsed(pairID: transcript.pairID, challengeDigest: challenge)
            else { throw CompanionPairingFailure.challengeConsumed }
            current.registry = registry
            current.registry.pairs.append(.init(
                pairID: transcript.pairID, epoch: transcript.epoch,
                macID: transcript.mac.installationID, phoneID: transcript.phone.installationID,
                localRole: role.rawValue,
                transcriptDigest: Data(SHA256.hash(data: transcript.encoded())), challengeDigest: challenge,
                issuedAtMilliseconds: transcript.issuedAtMilliseconds,
                expiresAtMilliseconds: transcript.expiresAtMilliseconds,
            ))
            try persist(&current)
            do {
                try secrets.insert(keys.macToPhone.withUnsafeBytes { Data($0) }, in: .channelKey(
                    pairID: transcript.pairID, epoch: transcript.epoch, direction: .macToPhone,
                ))
                try secrets.insert(keys.phoneToMac.withUnsafeBytes { Data($0) }, in: .channelKey(
                    pairID: transcript.pairID, epoch: transcript.epoch, direction: .phoneToMac,
                ))
            } catch { current.failed = true; throw error }
            removeChannelKeys(of: compacted)
        }
    }

    func confirmLocally(pairID: UUID, digest: Data, nowMilliseconds: UInt64) throws -> Data {
        try state.withLock { current in
            let index = try pendingIndex(current, pairID: pairID, digest: digest, now: nowMilliseconds)
            let pair = current.registry.pairs[index]
            let direction: CompanionSecureDirection = pair.localRole == 1 ? .macToPhone : .phoneToMac
            let key = try key(pair, direction: direction)
            let proof = Data(HMAC<SHA256>.authenticationCode(
                for: confirmationBytes(pair, role: pair.localRole),
                using: key,
            ))
            current.registry.pairs[index].localConfirmed = true
            try activateIfConfirmed(&current, index: index)
            try persist(&current)
            return proof
        }
    }

    func confirmPeer(pairID: UUID, digest: Data, proof: Data, nowMilliseconds: UInt64) throws {
        try state.withLock { current in
            let index = try pendingIndex(current, pairID: pairID, digest: digest, now: nowMilliseconds)
            let pair = current.registry.pairs[index]
            let peerRole: UInt8 = pair.localRole == 1 ? 2 : 1
            let direction: CompanionSecureDirection = peerRole == 1 ? .macToPhone : .phoneToMac
            guard proof.count == 32, try HMAC<SHA256>.isValidAuthenticationCode(
                proof, authenticating: confirmationBytes(pair, role: peerRole), using: key(pair, direction: direction),
            ) else { throw CompanionPairingFailure.confirmationMismatch }
            current.registry.pairs[index].peerConfirmed = true
            try activateIfConfirmed(&current, index: index)
            try persist(&current)
        }
    }

    func pendingIndex(_ current: State, pairID: UUID, digest: Data, now: UInt64) throws -> Int {
        try requireInstallation(current)
        let index = try current.registry.index(pairID)
        let pair = current.registry.pairs[index]
        guard pair.status == .pending, pair.transcriptDigest == digest,
              now <= pair.expiresAtMilliseconds,
              pair.issuedAtMilliseconds <= now || pair.issuedAtMilliseconds - now <= 60000 else {
            throw CompanionPairingFailure.confirmationMismatch
        }
        return index
    }

    func activateIfConfirmed(_ current: inout State, index: Int) throws {
        let pair = current.registry.pairs[index]
        guard pair.localConfirmed, pair.peerConfirmed else { return }
        _ = try key(pair, direction: .macToPhone)
        _ = try key(pair, direction: .phoneToMac)
        current.registry.pairs[index].status = .active
    }

    func persist(_ current: inout State) throws {
        do {
            try current.registry.advanceGeneration()
            try store.commit(current.registry, replacingGeneration: current.persistedGeneration)
            current.persistedGeneration = current.registry.generation
        } catch { current.failed = true; throw error }
    }

    private func key(_ pair: CompanionPairRegistry.Pair, direction: CompanionSecureDirection) throws -> SymmetricKey {
        try CompanionDeviceIdentity.channelKey(
            from: secrets,
            pairID: pair.pairID,
            epoch: pair.epoch,
            direction: direction,
        )
    }

    private func verifiedKey(
        _ pair: CompanionPairRegistry.Pair, direction: CompanionSecureDirection,
    ) throws -> SymmetricKey {
        let macToPhone = try key(pair, direction: .macToPhone)
        let phoneToMac = try key(pair, direction: .phoneToMac)
        return direction == .macToPhone ? macToPhone : phoneToMac
    }

    private func confirmationBytes(_ pair: CompanionPairRegistry.Pair, role: UInt8) -> Data {
        Data("TCPPAIR1.confirm".utf8) + Data([role]) + pair.transcriptDigest
    }

    public func snapshot() throws -> CompanionPairRegistry {
        try state.withLock { current in
            try requireInstallation(current)
            return current.registry
        }
    }

    public func grant(pairID: UUID, direction: CompanionSecureDirection) throws -> CompanionChannelGrant {
        try state.withLock { current in
            try requireInstallation(current)
            let pair = try current.registry.pairs[current.registry.index(pairID)]
            guard pair.status == .active else { throw CompanionPairingFailure.pairingRequired }
            return try CompanionChannelGrant(
                peer: .init(
                    pairID: pair.pairID, epoch: pair.epoch,
                    senderID: direction == .macToPhone ? pair.macID : pair.phoneID,
                    recipientID: direction == .macToPhone ? pair.phoneID : pair.macID,
                    direction: direction, key: verifiedKey(pair, direction: direction),
                ), generation: current.registry.generation, installationID: current.registry.installationID,
            )
        }
    }

    public func validate(_ grant: CompanionChannelGrant) throws {
        try state.withLock { current in
            try requireInstallation(current)
            let pair = try current.registry.pairs[current.registry.index(grant.peer.pairID)]
            guard grant.generation == current.registry.generation,
                  grant.installationID == current.registry.installationID,
                  pair.status == .active, pair.epoch == grant.peer.epoch,
                  grant.peer.senderID == (grant.peer.direction == .macToPhone ? pair.macID : pair.phoneID),
                  grant.peer.recipientID == (grant.peer.direction == .macToPhone ? pair.phoneID : pair.macID)
            else { throw CompanionPairingFailure.revoked }
            _ = try verifiedKey(pair, direction: grant.peer.direction)
        }
    }

    public func revoke(pairID: UUID) throws {
        try state.withLock { current in
            try requireInstallation(current)
            let index = try current.registry.index(pairID)
            let pair = current.registry.pairs[index]
            current.registry.pairs[index].status = .revoked
            do {
                // Retain old keys solely for history; fresh grants require active status and new pairing.
                try persist(&current)
            } catch {
                current.failed = true
                // If durable status could not be written, invalidate surviving authority on restart.
                try marker.invalidate()
                for direction in CompanionSecureDirection.allCases {
                    try secrets.remove(.channelKey(pairID: pairID, epoch: pair.epoch, direction: direction))
                }
                throw error
            }
        }
    }
}

public extension CompanionChannelAuthority {
    /// Historical read only, never a writer/effect grant. Root also keeps legacy state out of live authority.
    func openHistory(
        _ packet: Data, pairID: UUID, direction: CompanionSecureDirection, expectedRoute: CompanionSecureRoute,
        expectedUpdatedAtMilliseconds: UInt64, nowMilliseconds: UInt64, maximumValidityMilliseconds: UInt64,
    ) throws -> CompanionAuthenticatedPayload {
        try state.withLock { current in
            try requireInstallation(current)
            let pair = try current.registry.pairs[current.registry.index(pairID)]
            guard pair.localConfirmed, pair.peerConfirmed, pair.status != .pending,
                  expectedRoute.kind != "command", expectedRoute.kind != "voiceRequest" else {
                throw CompanionPairingFailure.pairingRequired
            }
            let peer = try CompanionSecurePeer(
                pairID: pair.pairID, epoch: pair.epoch,
                senderID: direction == .macToPhone ? pair.macID : pair.phoneID,
                recipientID: direction == .macToPhone ? pair.phoneID : pair.macID,
                direction: direction, key: key(pair, direction: direction),
            )
            return try CompanionSecureEnvelope.open(
                packet, peer: peer, expectedRoute: expectedRoute,
                expectedUpdatedAtMilliseconds: expectedUpdatedAtMilliseconds,
                nowMilliseconds: nowMilliseconds, maximumValidityMilliseconds: maximumValidityMilliseconds,
            )
        }
    }
}
