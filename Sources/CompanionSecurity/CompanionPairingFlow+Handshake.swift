import CryptoKit
import Foundation

public extension CompanionPairingFlow {
    /// Explicit Mac action. Offer is valid for at most 120 seconds and contains a new 256-bit secret.
    func beginMac(nowMilliseconds: UInt64) throws -> String {
        try state.withLock { current in
            guard role == .mac, current.phase == .idle else { throw CompanionPairingFlowFailure.wrongStep }
            guard nowMilliseconds <= UInt64.max - 120_000 else { throw CompanionSecurityFailure.malformed }
            let local = try identity()
            let offer = try CompanionPairingOffer(
                pairID: UUID(), epoch: 1, mac: local.endpoint,
                challenge: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) },
                issuedAtMilliseconds: nowMilliseconds, expiresAtMilliseconds: nowMilliseconds + 120_000,
                bootstrap: SymmetricKey(size: .bits256),
            )
            let exchange = try CompanionPairingExchange.offer(offer).encoded()
            current.offer = offer
            current.exchange = exchange
            current.phase = .awaitingPhoneJoin
            return exchange
        }
    }

    /// Explicit phone scan/paste. No trusted pair exists yet; output is public transcript plus phone proof.
    func acceptMacOffer(_ text: String, nowMilliseconds: UInt64) throws -> String {
        try state.withLock { current in
            guard role == .phone, current.phase == .idle else { throw CompanionPairingFlowFailure.wrongStep }
            guard case let .offer(offer) = try CompanionPairingExchange.decode(text) else {
                throw CompanionPairingFlowFailure.wrongExchange
            }
            try offer.validate(now: nowMilliseconds)
            let transcript = try offer.transcript(phone: identity().endpoint)
            let proof = try CompanionPairingKeys.proof(transcript: transcript, bootstrap: offer.bootstrap, role: .phone)
            let exchange = try CompanionPairingExchange.join(transcript, proof: proof).encoded()
            current.offer = offer
            current.transcript = transcript
            current.exchange = exchange
            current.phase = .awaitingMacProof
            return exchange
        }
    }

    /// Mac imports the exact response to its own offer; the existing controller consumes it durably once.
    func acceptPhoneJoin(_ text: String, nowMilliseconds: UInt64) throws -> String {
        try state.withLock { current in
            guard role == .mac, current.phase == .awaitingPhoneJoin, let offer = current.offer else {
                throw CompanionPairingFlowFailure.wrongStep
            }
            guard case let .join(transcript, proof) = try CompanionPairingExchange.decode(text),
                  offer.matches(transcript) else { throw CompanionPairingFlowFailure.wrongExchange }
            try offer.validate(now: nowMilliseconds)
            let localProof = try CompanionPairingKeys.proof(
                transcript: transcript, bootstrap: offer.bootstrap, role: .mac,
            )
            do {
                let pending = try prepare(transcript: transcript, offer: offer, proof: proof, now: nowMilliseconds)
                let exchange = try CompanionPairingExchange.prepared(
                    pairID: pending.pairID, digest: pending.transcriptDigest, proof: localProof,
                ).encoded()
                current.pending = pending
                current.transcript = transcript
                current.offer = nil
                current.exchange = exchange
                current.phase = .awaitingConfirmation
                return exchange
            } catch { fail(&current); throw error }
        }
    }

    /// Phone imports the authenticated Mac proof before presenting the matching verification code.
    func acceptMacProof(_ text: String, nowMilliseconds: UInt64) throws {
        try state.withLock { current in
            guard role == .phone, current.phase == .awaitingMacProof,
                  let offer = current.offer, let transcript = current.transcript else {
                throw CompanionPairingFlowFailure.wrongStep
            }
            guard case let .prepared(pairID, digest, proof) = try CompanionPairingExchange.decode(text),
                  pairID == transcript.pairID, digest == Data(SHA256.hash(data: transcript.encoded())) else {
                throw CompanionPairingFlowFailure.wrongExchange
            }
            try offer.validate(now: nowMilliseconds)
            do {
                current.pending = try prepare(
                    transcript: transcript, offer: offer, proof: proof, now: nowMilliseconds,
                )
                current.offer = nil
                current.exchange = nil
                current.phase = .awaitingConfirmation
            } catch { fail(&current); throw error }
        }
    }
}
