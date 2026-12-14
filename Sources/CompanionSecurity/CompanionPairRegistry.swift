import Foundation

public enum CompanionPairingFailure: LocalizedError, Equatable, Sendable {
    case invalidRegistry, installationMismatch, challengeConsumed, confirmationMismatch
    case pairingRequired, revoked, storageFailure

    public var errorDescription: String? {
        switch self {
        case .pairingRequired, .installationMismatch:
            String(localized: "iPhone und Mac sind noch nicht sicher gekoppelt. Bitte zuerst koppeln.", bundle: .main)
        case .revoked:
            String(localized: "Die Kopplung wurde widerrufen. Bitte iPhone und Mac neu koppeln.", bundle: .main)
        case .challengeConsumed, .confirmationMismatch:
            String(localized: "Die Kopplung wurde nicht bestätigt. Bitte erneut koppeln.", bundle: .main)
        case .invalidRegistry, .storageFailure:
            String(localized: "Der lokale Kopplungsspeicher ist nicht lesbar.", bundle: .main)
        }
    }
}

/// Contains opaque identities and hashes, never bootstrap secrets, channel keys or chat content.
public struct CompanionPairRegistry: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case pending, active, revoked }

    public struct Pair: Codable, Equatable, Sendable {
        public let pairID: UUID
        public let epoch: UInt64
        public let macID: UUID
        public let phoneID: UUID
        public let localRole: UInt8
        public let transcriptDigest: Data
        public let challengeDigest: Data
        public let issuedAtMilliseconds: UInt64
        public let expiresAtMilliseconds: UInt64
        public internal(set) var localConfirmed = false
        public internal(set) var peerConfirmed = false
        public internal(set) var status = Status.pending
    }

    /// Replay evidence of a pair that never became active (expired or revoked before both
    /// confirmations): only its identity and challenge digest are kept (ADR 0036).
    public struct Consumed: Codable, Equatable, Sendable {
        public let pairID: UUID
        public let challengeDigest: Data
    }

    /// Bounded replay evidence; reaching it fails closed like a full registry (ADR 0036).
    public static let consumedLimit = 2048

    /// 1 while nothing was compacted; 2 once `consumed` holds evidence, so an older app that only
    /// knows version 1 rejects the file instead of overlooking consumed challenges.
    public private(set) var version: UInt8
    public let installationID: UUID
    public private(set) var generation: UInt64
    public internal(set) var pairs: [Pair]
    public internal(set) var consumed: [Consumed]

    public init(installationID: UUID) {
        version = 1
        self.installationID = installationID
        generation = 1
        pairs = []
        consumed = []
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(UInt8.self, forKey: .version)
        installationID = try container.decode(UUID.self, forKey: .installationID)
        generation = try container.decode(UInt64.self, forKey: .generation)
        pairs = try container.decode([Pair].self, forKey: .pairs)
        consumed = try container.decodeIfPresent([Consumed].self, forKey: .consumed) ?? []
    }

    private enum CodingKeys: String, CodingKey {
        case version, installationID, generation, pairs, consumed
    }

    public func validate() throws {
        let ids = pairs.map(\.pairID) + consumed.map(\.pairID)
        let digests = pairs.map(\.challengeDigest) + consumed.map(\.challengeDigest)
        guard version == 1 ? consumed.isEmpty : version == 2, generation > 0, pairs.count <= 128,
              consumed.count <= Self.consumedLimit, consumed.allSatisfy({ $0.challengeDigest.count == 32 }),
              Set(ids).count == ids.count, Set(digests).count == digests.count else {
            throw CompanionPairingFailure.invalidRegistry
        }
        for pair in pairs {
            guard pair.epoch > 0, pair.macID != pair.phoneID,
                  pair.transcriptDigest.count == 32, pair.challengeDigest.count == 32,
                  pair.localRole == 1 || pair.localRole == 2,
                  installationID == (pair.localRole == 1 ? pair.macID : pair.phoneID),
                  pair.expiresAtMilliseconds >= pair.issuedAtMilliseconds,
                  pair.expiresAtMilliseconds - pair.issuedAtMilliseconds <= 120_000,
                  pair.status != .active || (pair.localConfirmed && pair.peerConfirmed) else {
                throw CompanionPairingFailure.invalidRegistry
            }
        }
    }

    /// Durable replay evidence and confirmations are append-only; generations never roll back.
    public func validateSuccessor(of previous: Self?) throws {
        try validate()
        guard let previous else {
            guard version == 1, (generation == 1 && pairs.isEmpty) || (generation == 2 && pairs.count == 1),
                  pairs.allSatisfy({ $0.status == .pending && !$0.localConfirmed && !$0.peerConfirmed }) else {
                throw CompanionPairingFailure.invalidRegistry
            }
            return
        }
        try previous.validate()
        guard installationID == previous.installationID, previous.generation < UInt64.max,
              generation == previous.generation + 1, version >= previous.version,
              consumed.starts(with: previous.consumed) else { throw CompanionPairingFailure.invalidRegistry }
        // Evidence only grows, and only from pairs this step compacted.
        let added = consumed.dropFirst(previous.consumed.count)
        for entry in added {
            guard let old = previous.pairs.first(where: { $0.pairID == entry.pairID }),
                  old.challengeDigest == entry.challengeDigest, old.isCompactable,
                  !pairs.contains(where: { $0.pairID == entry.pairID }) else {
                throw CompanionPairingFailure.invalidRegistry
            }
        }
        for old in previous.pairs {
            guard let current = pairs.first(where: { $0.pairID == old.pairID }) else {
                guard added.contains(where: { $0.pairID == old.pairID }) else {
                    throw CompanionPairingFailure.invalidRegistry
                }
                continue
            }
            try current.validateSuccessor(of: old)
        }
        for new in pairs where !previous.pairs.contains(where: { $0.pairID == new.pairID }) {
            guard new.status == .pending, !new.localConfirmed, !new.peerConfirmed else {
                throw CompanionPairingFailure.invalidRegistry
            }
        }
    }

    /// Moves every pair that never became active and is revoked or expired at `nowMilliseconds`
    /// into `consumed`, in registry order. Idempotent; active pairs and revoked pairs that were
    /// confirmed on both sides (retained history) stay complete.
    /// Returns the compacted pairs, so the caller can drop their unused channel keys.
    @discardableResult
    mutating func compact(nowMilliseconds: UInt64) throws -> [Pair] {
        let movable = pairs.filter {
            $0.isCompactable && ($0.status == .revoked || nowMilliseconds > $0.expiresAtMilliseconds)
        }
        guard !movable.isEmpty else { return [] }
        guard consumed.count + movable.count <= Self.consumedLimit else {
            throw CompanionPairingFailure.invalidRegistry
        }
        consumed += movable.map { Consumed(pairID: $0.pairID, challengeDigest: $0.challengeDigest) }
        pairs.removeAll { pair in movable.contains { $0.pairID == pair.pairID } }
        version = 2
        return movable
    }

    /// The pair ID or challenge was already used, kept in full or as compacted evidence.
    func hasUsed(pairID: UUID, challengeDigest: Data) -> Bool {
        pairs.contains { $0.pairID == pairID || $0.challengeDigest == challengeDigest }
            || consumed.contains { $0.pairID == pairID || $0.challengeDigest == challengeDigest }
    }

    mutating func advanceGeneration() throws {
        guard generation < UInt64.max else { throw CompanionPairingFailure.invalidRegistry }
        generation += 1
    }

    func index(_ pairID: UUID) throws -> Int {
        guard let index = pairs.firstIndex(where: { $0.pairID == pairID }) else {
            throw CompanionPairingFailure.pairingRequired
        }
        return index
    }
}

extension CompanionPairRegistry.Pair {
    /// Never active: not confirmed on both sides and not active.
    var isCompactable: Bool {
        status != .active && !(localConfirmed && peerConfirmed)
    }
}

private extension CompanionPairRegistry.Pair {
    func validateSuccessor(of old: Self) throws {
        guard epoch == old.epoch, macID == old.macID, phoneID == old.phoneID, localRole == old.localRole,
              transcriptDigest == old.transcriptDigest, challengeDigest == old.challengeDigest,
              issuedAtMilliseconds == old.issuedAtMilliseconds, expiresAtMilliseconds == old.expiresAtMilliseconds,
              !old.localConfirmed || localConfirmed, !old.peerConfirmed || peerConfirmed,
              old.status != .revoked || status == .revoked,
              old.status != .active || status == .active || status == .revoked else {
            throw CompanionPairingFailure.invalidRegistry
        }
    }
}
