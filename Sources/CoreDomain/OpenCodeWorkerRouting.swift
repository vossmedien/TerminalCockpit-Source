import Foundation

/// Which OpenCode DeepSeek model a worker gets. User decision 12.11.2026 (TC#73) replaces the rule of
/// 1.11.2026 (free first): the Go model on an account whose Go allowance is open, otherwise the free
/// DeepSeek model as the substitute; back to Go once its allowance is open again. Never another provider,
/// never a silent provider change.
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

    /// Both OpenCode accounts share the two routes, in the caller's fixed order. An account whose Go
    /// route is open (`goOpen`) comes first; then one whose free limit is not reached; a limited account is
    /// taken when all are limited, so a later reading may still open a route there. An `exhausted` account
    /// (the caller's reading: neither its free models nor its Go route are open) is never chosen: with
    /// nothing else left there is no account, and the caller refuses (TC#50). Never another provider.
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

/// Providers the Cockpit never chooses on its own (user decision 12.11.2026, TC#73): the DeepSeek API bills
/// real money per use while the OpenCode Go accounts carry an allowance. Automatic routing, account bindings
/// and limit or group switches skip them; only a request that names the provider or one of its accounts
/// gets them.
public enum AutomaticWorkerProviders {
    public static let explicitOnly: Set<String> = ["deepseek"]

    /// `named` is the provider the request or caller named itself (nil: none).
    public static func admits(_ provider: String, named: String? = nil) -> Bool {
        let provider = provider.lowercased()
        return !explicitOnly.contains(provider) || named?.lowercased() == provider
    }
}
