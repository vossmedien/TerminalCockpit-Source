import CryptoKit
import Foundation
import Synchronization

public enum CompanionPairingFlowFailure: Error, Equatable, Sendable {
    case wrongStep, wrongExchange
}

/// One transient pairing attempt. UI explicitly transfers exchanges and confirms the displayed code.
/// No timers, Cloud writes, key publication, access-level changes or automatic re-pairing.
public final class CompanionPairingFlow: Sendable {
    public enum Phase: Sendable, Equatable {
        case idle, awaitingPhoneJoin, awaitingMacProof, awaitingConfirmation, paired, cancelled, failed
    }

    public struct Snapshot: Sendable {
        public let phase: Phase
        public let pending: CompanionPairingController.PendingConfirmation?
        public let expiresAtMilliseconds: UInt64?
        public let localConfirmed: Bool
        public let peerConfirmed: Bool
        /// May contain the secret QR bootstrap while offering. Never persist, log or cloud-sync.
        public let exchange: String?
    }

    struct Identity: Sendable {
        let installationID: UUID
        let key: Curve25519.KeyAgreement.PrivateKey

        var endpoint: CompanionPairingEndpoint {
            get throws {
                try .init(installationID: installationID, agreementPublicKey: key.publicKey.rawRepresentation)
            }
        }
    }

    struct State {
        var phase = Phase.idle
        var offer: CompanionPairingOffer?
        var transcript: CompanionPairingTranscript?
        var pending: CompanionPairingController.PendingConfirmation?
        var exchange: String?
    }

    let session: CompanionSecuritySession
    let role: CompanionPairingKeys.Role
    let identity: @Sendable () throws -> Identity
    let state = Mutex(State())

    /// Module-internal: the session factory owns fail-closed installation/key preparation.
    init(
        session: CompanionSecuritySession, role: CompanionPairingKeys.Role,
        identity: @escaping @Sendable () throws -> Identity,
    ) {
        self.session = session
        self.role = role
        self.identity = identity
    }

    public func snapshot(nowMilliseconds: UInt64) throws -> Snapshot {
        try state.withLock { current in
            if let pending = current.pending {
                return try session.withPairingAuthority { authority in
                    let pair = try matchingPair(pending, authority: authority)
                    guard pair.status == .active || nowMilliseconds <= pair.expiresAtMilliseconds else {
                        throw CompanionSecurityFailure.expired
                    }
                    return Snapshot(
                        phase: pair.status == .active ? .paired : current.phase, pending: pending,
                        expiresAtMilliseconds: pair.expiresAtMilliseconds,
                        localConfirmed: pair.localConfirmed, peerConfirmed: pair.peerConfirmed,
                        exchange: current.exchange,
                    )
                }
            }
            try current.offer?.validate(now: nowMilliseconds)
            return Snapshot(
                phase: current.phase, pending: nil, expiresAtMilliseconds: current.offer?.expiresAtMilliseconds,
                localConfirmed: false, peerConfirmed: false, exchange: current.exchange,
            )
        }
    }

    /// Closing/cancelling a prepared attempt durably revokes it; old history keys remain retained.
    public func cancel() throws {
        try state.withLock { current in
            if let pending = current.pending {
                try session.withPairingAuthority { authority in
                    guard try matchingPair(pending, authority: authority).status != .active else {
                        throw CompanionPairingFlowFailure.wrongStep
                    }
                    try CompanionPairingController(authority: authority).cancel(pending)
                }
            }
            current = State()
            current.phase = .cancelled
        }
    }

    func prepare(
        transcript: CompanionPairingTranscript, offer: CompanionPairingOffer, proof: Data, now: UInt64,
    ) throws -> CompanionPairingController.PendingConfirmation {
        let local = try identity()
        return try session.withPairingAuthority { authority in
            guard try !authority.snapshot().pairs.contains(where: { $0.status == .active }) else {
                throw CompanionPairingFailure.pairingRequired
            }
            return try CompanionPairingController(authority: authority).prepare(
                transcript: transcript, bootstrap: offer.bootstrap, privateKey: local.key, role: role,
                peerProof: proof, nowMilliseconds: now,
            )
        }
    }

    func matchingPair(
        _ pending: CompanionPairingController.PendingConfirmation, authority: CompanionChannelAuthority,
    ) throws -> CompanionPairRegistry.Pair {
        let registry = try authority.snapshot()
        guard !registry.pairs.contains(where: { $0.status == .active && $0.pairID != pending.pairID }) else {
            throw CompanionPairingFailure.pairingRequired
        }
        guard let pair = registry.pairs.first(where: { $0.pairID == pending.pairID }),
              pair.transcriptDigest == pending.transcriptDigest, pair.localRole == role.rawValue,
              pair.status != .revoked else { throw CompanionPairingFailure.revoked }
        return pair
    }

    func requirePending(_ current: State, now: UInt64) throws -> CompanionPairingController.PendingConfirmation {
        guard current.phase == .awaitingConfirmation, let pending = current.pending,
              let transcript = current.transcript else { throw CompanionPairingFlowFailure.wrongStep }
        try transcript.validate(nowMilliseconds: now)
        return pending
    }

    func fail(_ current: inout State) {
        // Durable consumed challenge/partial-key evidence is never deleted or retried by this flow.
        current.offer = nil
        current.exchange = nil
        current.phase = .failed
    }
}
