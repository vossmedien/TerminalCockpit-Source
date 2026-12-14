import Foundation

public extension CompanionPairingFlow {
    /// UI must pass the exact displayed pending value after the user's explicit matching-code action.
    /// Imported peer proof is never interpreted as this local action.
    func confirmLocally(
        displayed: CompanionPairingController.PendingConfirmation, nowMilliseconds: UInt64,
    ) throws -> String {
        try state.withLock { current in
            let pending = try requirePending(current, now: nowMilliseconds)
            guard displayed == pending else { throw CompanionPairingFailure.confirmationMismatch }
            do {
                let proof = try session.withPairingAuthority { authority in
                    guard try !matchingPair(pending, authority: authority).localConfirmed else {
                        throw CompanionPairingFlowFailure.wrongStep
                    }
                    return try CompanionPairingController(authority: authority).confirmLocally(
                        pending, nowMilliseconds: nowMilliseconds,
                    )
                }
                let exchange = try CompanionPairingExchange.confirmation(
                    pairID: pending.pairID, digest: pending.transcriptDigest, sender: role, proof: proof,
                ).encoded()
                current.exchange = exchange
                return exchange
            } catch let error as CompanionPairingFlowFailure {
                throw error
            } catch { fail(&current); throw error }
        }
    }

    /// The same pending pair/transcript and opposite role must authenticate the peer's explicit confirmation.
    func receivePeerConfirmation(_ text: String, nowMilliseconds: UInt64) throws {
        try state.withLock { current in
            let pending = try requirePending(current, now: nowMilliseconds)
            guard case let .confirmation(pairID, digest, sender, proof) = try CompanionPairingExchange.decode(text),
                  pairID == pending.pairID, digest == pending.transcriptDigest, sender != role else {
                throw CompanionPairingFlowFailure.wrongExchange
            }
            try session.withPairingAuthority { authority in
                guard try !matchingPair(pending, authority: authority).peerConfirmed else {
                    throw CompanionPairingFlowFailure.wrongStep
                }
                try CompanionPairingController(authority: authority).receivePeerConfirmation(
                    proof, for: pending, nowMilliseconds: nowMilliseconds,
                )
            }
        }
    }
}
