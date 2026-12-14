import CryptoKit
import Foundation
import Synchronization

/// One TCPPAIR2 pairing attempt (ADR 0036) over an untrusted channel. Messages carry no secret;
/// the Mac's nonce stays local until it has the iPhone's join, and each device shows the code
/// only after both nonces are known and the commitment holds. Both users still confirm locally.
/// A foreign or unopenable message is dropped without ending the attempt.
public final class CompanionPairingFlowV2: Sendable {
    public enum Phase: Sendable, Equatable {
        case idle, awaitingJoin, awaitingReveal, awaitingConfirmation, paired, cancelled, failed
    }

    public struct Snapshot: Sendable, Equatable {
        public let phase: Phase
        public let pending: CompanionPairingController.PendingConfirmation?
        public let expiresAtMilliseconds: UInt64?
        public let localConfirmed: Bool
        public let peerConfirmed: Bool
    }

    struct State {
        var phase = Phase.idle
        var offer: CompanionPairingV2Message.Offer?
        var join: CompanionPairingV2Message.Join?
        var macNonce: Data?
        var ephemeral: Curve25519.KeyAgreement.PrivateKey?
        var transcript: CompanionPairingTranscript?
        var prepared: CompanionPairingController.PreparedV2?
    }

    let base: CompanionPairingFlow
    let state = Mutex(State())

    /// Uses the session, role and fail-closed identity of an existing flow from `makePairingFlow()`.
    public init(_ flow: CompanionPairingFlow) {
        base = flow
    }

    public var role: CompanionPairingKeys.Role {
        base.role
    }

    /// M1. Explicit Mac action; valid for at most 120 seconds. Refused while the attempt limit
    /// pauses pairing or another prepared attempt of this device is still open.
    public func beginMac(nowMilliseconds: UInt64, attempts: CompanionPairingAttempts) throws
        -> CompanionPairingV2Message {
        try state.withLock { current in
            guard base.role == .mac, current.phase == .idle else { throw CompanionPairingFlowFailure.wrongStep }
            guard nowMilliseconds <= UInt64.max - 120_000 else { throw CompanionSecurityFailure.malformed }
            if let until = attempts.blockedUntil(CompanionPairingV2.date(nowMilliseconds)) {
                throw CompanionPairingV2Failure.paused(until: until)
            }
            let mac = try base.identity().endpoint
            try requireNoOpenAttempt(now: nowMilliseconds)
            let pairID = UUID()
            let nonce = CompanionPairingV2.nonce()
            let ephemeral = Curve25519.KeyAgreement.PrivateKey()
            let macEphemeral = ephemeral.publicKey.rawRepresentation
            let offer = CompanionPairingV2Message.Offer(
                pairID: pairID, epoch: 1, mac: mac, macEphemeral: macEphemeral,
                issuedAtMilliseconds: nowMilliseconds, expiresAtMilliseconds: nowMilliseconds + 120_000,
                commit: CompanionPairingV2.commit(
                    pairID: pairID, mac: mac, macEphemeral: macEphemeral, macNonce: nonce,
                ),
            )
            current.offer = offer
            current.macNonce = nonce
            current.ephemeral = ephemeral
            current.phase = .awaitingJoin
            return .offer(offer)
        }
    }

    /// M2. Explicit iPhone action on one received offer; reveals only the iPhone's own nonce.
    public func acceptOffer(_ message: CompanionPairingV2Message, nowMilliseconds: UInt64)
        throws -> CompanionPairingV2Message {
        try state.withLock { current in
            guard base.role == .phone, current.phase == .idle else { throw CompanionPairingFlowFailure.wrongStep }
            guard case let .offer(offer) = message, offer.epoch > 0,
                  offer.expiresAtMilliseconds >= offer.issuedAtMilliseconds,
                  offer.expiresAtMilliseconds - offer.issuedAtMilliseconds <= 120_000
            else { throw CompanionPairingV2Failure.foreignMessage }
            // An offer outside its time window is someone else's message, not the end of this attempt.
            guard (try? CompanionPairingV2.validate(offer, now: nowMilliseconds)) != nil else {
                throw CompanionPairingV2Failure.foreignMessage
            }
            let phone = try base.identity().endpoint
            try requireNoOpenAttempt(now: nowMilliseconds)
            guard phone.installationID != offer.mac.installationID else {
                throw CompanionPairingV2Failure.foreignMessage
            }
            let ephemeral = Curve25519.KeyAgreement.PrivateKey()
            guard CompanionPairingV2.agrees(ephemeral, with: offer.macEphemeral) else {
                throw CompanionPairingV2Failure.foreignMessage
            }
            let join = try CompanionPairingV2Message.Join(
                pairID: offer.pairID, phone: phone, phoneEphemeral: ephemeral.publicKey.rawRepresentation,
                phoneNonce: CompanionPairingV2.nonce(), offerDigest: CompanionPairingV2.digest(.offer(offer)),
            )
            current.offer = offer
            current.join = join
            current.ephemeral = ephemeral
            current.phase = .awaitingReveal
            return .join(join)
        }
    }

    /// M3. The Mac reveals its nonce only for a join to its own offer, then shows the code. A join
    /// to another offer is dropped; the first matching join wins.
    public func acceptJoin(_ message: CompanionPairingV2Message, nowMilliseconds: UInt64)
        throws -> CompanionPairingV2Message {
        try state.withLock { current in
            guard base.role == .mac, current.phase == .awaitingJoin, let offer = current.offer,
                  let nonce = current.macNonce, let ephemeral = current.ephemeral
            else { throw CompanionPairingFlowFailure.wrongStep }
            guard case let .join(join) = message, join.pairID == offer.pairID,
                  try join.offerDigest == CompanionPairingV2.digest(.offer(offer)),
                  join.phone.installationID != offer.mac.installationID,
                  CompanionPairingV2.agrees(ephemeral, with: join.phoneEphemeral)
            else { throw CompanionPairingV2Failure.foreignMessage }
            do {
                try CompanionPairingV2.validate(offer, now: nowMilliseconds)
                let reveal = try CompanionPairingV2Message.Reveal(
                    pairID: offer.pairID, macNonce: nonce, joinDigest: CompanionPairingV2.digest(.join(join)),
                )
                try prepare(
                    &current, offer: offer, join: join, macNonce: nonce,
                    agreement: (ephemeral, join.phoneEphemeral), now: nowMilliseconds,
                )
                return .reveal(reveal)
            } catch { fail(&current); throw error }
        }
    }

    /// The iPhone checks the commitment before it derives keys and shows the code. A reveal for
    /// another join or one that does not open the commitment is dropped; the attempt stays open.
    public func acceptReveal(_ message: CompanionPairingV2Message, nowMilliseconds: UInt64) throws {
        try state.withLock { current in
            guard base.role == .phone, current.phase == .awaitingReveal, let offer = current.offer,
                  let join = current.join, let ephemeral = current.ephemeral
            else { throw CompanionPairingFlowFailure.wrongStep }
            guard case let .reveal(reveal) = message, reveal.pairID == offer.pairID,
                  try reveal.joinDigest == CompanionPairingV2.digest(.join(join)),
                  CompanionPairingV2.commit(
                      pairID: offer.pairID, mac: offer.mac, macEphemeral: offer.macEphemeral,
                      macNonce: reveal.macNonce,
                  ) == offer.commit
            else { throw CompanionPairingV2Failure.foreignMessage }
            do {
                try CompanionPairingV2.validate(offer, now: nowMilliseconds)
                try prepare(
                    &current, offer: offer, join: join, macNonce: reveal.macNonce,
                    agreement: (ephemeral, offer.macEphemeral), now: nowMilliseconds,
                )
            } catch { fail(&current); throw error }
        }
    }
}

private extension CompanionPairingFlowV2 {
    /// `agreement` is this attempt's ephemeral private key and the peer's ephemeral public key.
    func prepare(
        _ current: inout State, offer: CompanionPairingV2Message.Offer, join: CompanionPairingV2Message.Join,
        macNonce: Data, agreement: (Curve25519.KeyAgreement.PrivateKey, Data), now: UInt64,
    ) throws {
        let transcript = try CompanionPairingV2.transcript(offer: offer, join: join, macNonce: macNonce)
        let salt = CompanionPairingV2.salt(macNonce: macNonce, phoneNonce: join.phoneNonce)
        _ = try base.identity()
        current.prepared = try base.session.withPairingAuthority { authority in
            let pairs = try authority.snapshot().pairs
            guard !pairs.contains(where: { $0.status == .active }) else {
                throw CompanionPairingFailure.pairingRequired
            }
            // Re-checked under the same authority call, so two attempts cannot both reach a code.
            guard !pairs.contains(where: { $0.status == .pending && now <= $0.expiresAtMilliseconds }) else {
                throw CompanionPairingV2Failure.attemptOpen
            }
            return try CompanionPairingController(authority: authority).prepareV2(
                transcript: transcript, salt: salt, ephemeral: agreement.0, peerEphemeral: agreement.1,
                role: base.role, nowMilliseconds: now,
            )
        }
        current.transcript = transcript
        current.macNonce = nil
        current.ephemeral = nil
        current.phase = .awaitingConfirmation
    }

    /// One open attempt per device: a prepared, unexpired pending pair blocks a second one.
    func requireNoOpenAttempt(now: UInt64) throws {
        try base.session.withPairingAuthority { authority in
            let open = try authority.snapshot().pairs.contains {
                $0.status == .pending && now <= $0.expiresAtMilliseconds
            }
            if open {
                throw CompanionPairingV2Failure.attemptOpen
            }
        }
    }

    func fail(_ current: inout State) {
        current.macNonce = nil
        current.ephemeral = nil
        current.phase = .failed
    }
}
