import Foundation

public enum OpenCodeWorkerTier: String, Codable, Equatable, Sendable {
    case free
    case go
}

/// Availability of one tier, as the caller observed it (catalog, quota or a 429 from the turn).
public enum OpenCodeTierState: String, Codable, Equatable, Sendable {
    case available
    case limited
    case unavailable
}

public struct OpenCodeWorkerChoice: Equatable, Sendable {
    public let model: String
    public let tier: OpenCodeWorkerTier
    /// Why this model runs, for the tile and the status line.
    public let reason: String
    /// True when the Go model was not usable and the free model took over.
    public let isFallback: Bool

    public init(model: String, tier: OpenCodeWorkerTier, reason: String, isFallback: Bool) {
        self.model = model
        self.tier = tier
        self.reason = reason
        self.isFallback = isFallback
    }
}

/// The one resolution point for the two DeepSeek routes. The policy is data: the free model only
/// runs with a recorded zero-retention policy, exactly like every other external target (K6). An
/// unproven policy blocks the free route; both routes are the same provider family, so the provider
/// never changes silently.
public enum OpenCodeWorkerRouting {
    public static let freeModel = "opencode/deepseek-v4.1-flash-free"
    public static let goModel = "opencode-go/deepseek-v4.1-flash"

    /// `go` is the account's Go route (its allowance), `freePolicy` the recorded policy of the free model
    /// (`nil` = unknown). The Go model runs whenever its route is open; the free model follows on a used-up
    /// allowance or an outage, and only with a zero-retention policy. Choosing again once the allowance
    /// is open returns to Go without any sticky state.
    public static func choose(
        go: OpenCodeTierState, free: OpenCodeTierState, freePolicy: ModelDataPolicy?,
    ) -> OpenCodeWorkerChoice? {
        if go == .available {
            return OpenCodeWorkerChoice(
                model: goModel, tier: .go, reason: "Go-Modell mit offenem Kontingent.", isFallback: false,
            )
        }
        guard free == .available, freePolicy == .zeroRetention else { return nil }
        let reason = switch go {
        case .limited: "Go-Kontingent erschöpft; Gratismodell übernimmt, Rückkehr nach dem Reset automatisch."
        case .unavailable, .available: "Go-Modell nicht verfügbar; Gratismodell übernimmt, Rückkehr automatisch."
        }
        return OpenCodeWorkerChoice(model: freeModel, tier: .free, reason: reason, isFallback: true)
    }

    public static func account(
        _ accounts: [String], preferred: String?, limited: Set<String>, exhausted: Set<String> = [],
        goOpen: Set<String> = [],
    ) -> String? {
        let usable = accounts.filter { !exhausted.contains($0) }
        guard !usable.isEmpty else { return nil }
        let ordered = preferred.flatMap { first in
            exhausted.contains(first) || usable.first == first ? usable : [first] + usable.filter { $0 != first }
        } ?? usable
        return ordered.first { goOpen.contains($0) } ?? ordered.first { !limited.contains($0) } ?? ordered.first
    }
}

public enum AutomaticWorkerProviders {
    public static let explicitOnly: Set<String> = ["deepseek"]

    /// `named` is the provider the request or caller named itself (nil: none).
    public static func admits(_ provider: String, named: String? = nil) -> Bool {
        let provider = provider.lowercased()
        return !explicitOnly.contains(provider) || named?.lowercased() == provider
    }
}
