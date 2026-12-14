import CryptoKit
import Foundation
import Synchronization

/// TCPPAIR2 confirmations, snapshot and cancel (ADR 0036); the exchange steps are in CompanionPairingFlow+V2.swift.
public extension CompanionPairingFlowV2 {
    func snapshot(nowMilliseconds: UInt64) throws -> Snapshot {
        try state.withLock { current in
            guard let pending = current.prepared?.pending else {
                return Snapshot(
                    phase: current.phase, pending: nil, expiresAtMilliseconds: current.offer?.expiresAtMilliseconds,
                    localConfirmed: false, peerConfirmed: false,
                )
            }
            return try base.session.withPairingAuthority { authority in
                let pair = try base.matchingPair(pending, authority: authority)
                guard pair.status == .active || nowMilliseconds <= pair.expiresAtMilliseconds else {
                    throw CompanionSecurityFailure.expired
                }
                return Snapshot(
                    phase: pair.status == .active ? .paired : current.phase, pending: pending,
                    expiresAtMilliseconds: pair.expiresAtMilliseconds,
                    localConfirmed: pair.localConfirmed, peerConfirmed: pair.peerConfirmed,
                )
            }
        }
    }

    /// M4/M5. Only for the exact code the user saw and accepted on this device.
    func confirmLocally(
        displayed: CompanionPairingController.PendingConfirmation, nowMilliseconds: UInt64,
    ) throws -> CompanionPairingV2Message {
        try state.withLock { current in
            let prepared = try requirePrepared(current, now: nowMilliseconds)
            guard displayed == prepared.pending else { throw CompanionPairingFailure.confirmationMismatch }
            let proof = try base.session.withPairingAuthority { authority in
                try CompanionPairingController(authority: authority)
                    .confirmLocallyV2(prepared, nowMilliseconds: nowMilliseconds)
            }
            return .confirmation(
                pairID: prepared.pending.pairID, digest: prepared.pending.transcriptDigest,
                sender: base.role, proof: proof,
            )
        }
    }

    /// The peer's confirmation is a MAC under the peer's confirmation key; it never replaces the
    /// local one. A confirmation for another pair or reflected from this device is dropped.
    func receivePeerConfirmation(_ message: CompanionPairingV2Message, nowMilliseconds: UInt64) throws {
        try state.withLock { current in
            let prepared = try requirePrepared(current, now: nowMilliseconds)
            guard case let .confirmation(pairID, digest, sender, proof) = message,
                  pairID == prepared.pending.pairID, digest == prepared.pending.transcriptDigest,
                  sender != base.role
            else { throw CompanionPairingV2Failure.foreignMessage }
            do {
                try base.session.withPairingAuthority { authority in
                    try CompanionPairingController(authority: authority)
                        .receivePeerConfirmationV2(proof, for: prepared, nowMilliseconds: nowMilliseconds)
                }
            } catch CompanionPairingFailure.confirmationMismatch {
                // A proof that does not verify is dropped; the pair stays pending for the real one.
                throw CompanionPairingV2Failure.foreignMessage
            }
        }
    }

    /// Cancelling a prepared attempt durably revokes it; an idle or waiting attempt just ends.
    func cancel() throws {
        try state.withLock { current in
            if let pending = current.prepared?.pending {
                try base.session.withPairingAuthority { authority in
                    guard try base.matchingPair(pending, authority: authority).status != .active else {
                        throw CompanionPairingFlowFailure.wrongStep
                    }
                    try CompanionPairingController(authority: authority).cancel(pending)
                }
            }
            current = State()
            current.phase = .cancelled
        }
    }
}

private extension CompanionPairingFlowV2 {
    func requirePrepared(_ current: State, now: UInt64) throws -> CompanionPairingController.PreparedV2 {
        guard current.phase == .awaitingConfirmation, let prepared = current.prepared,
              let transcript = current.transcript else { throw CompanionPairingFlowFailure.wrongStep }
        try transcript.validate(nowMilliseconds: now)
        return prepared
    }
}
