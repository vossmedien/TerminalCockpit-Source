import Foundation

/// Which account a profile may use. It names a rule, never a concrete account by default, so the
/// existing account choice keeps working and the mode adds no provider switch (ADR 0025, 0057).
public enum WorkerProfileAccountFilter: Codable, Equatable, Hashable, Sendable {
    /// Only subscription accounts, never an API account billed per use.
    case subscriptionOnly
    /// Only accounts the profile's model runs on without per-token billing (the free OpenCode route);
    /// chosen by the user in the profile, never the default (K5).
    case freeOnly
    /// Exactly one named account.
    case named(AccountID)
}

/// The one worker profile of the saving mode (ADR 0057, SPAR-AC-4): data, not a provider switch. It
/// applies only when the account's catalog confirms the model and the effort.
public struct WorkerProfile: Codable, Equatable, Hashable, Sendable {
    /// Provider ID as the CLI addresses it, e.g. `opencode`, `claude`, `codex`.
    public var providerID: String
    /// Model ID or `provider/model`; both forms compare equal for the same model.
    public var modelID: String
    /// The requested effort must not exceed this one (`low` < `medium` < `high`).
    public var effort: String
    public var accountFilter: WorkerProfileAccountFilter
    /// Classes above this one are refused with a proposal to split the work.
    public var maxTaskClass: DelegationTaskClass
    /// The most sensitive data class this provider may see at all. Default `unknown`: the per-project
    /// release (D2) stays the one gate, so a release is not void from the start; the user may tighten
    /// it per profile.
    public var dataClassCeiling: ProjectDataClass
    /// The provider policy recorded for this profile (K6). A catalog's own recorded policy wins when
    /// it is stricter; `unknown` blocks until the user records one.
    public var dataPolicy: ModelDataPolicy

    public init(
        providerID: String, modelID: String, effort: String,
        accountFilter: WorkerProfileAccountFilter = .subscriptionOnly,
        maxTaskClass: DelegationTaskClass = .routine,
        dataClassCeiling: ProjectDataClass = .unknown,
        dataPolicy: ModelDataPolicy = .unknown,
    ) {
        self.providerID = providerID
        self.modelID = modelID
        self.effort = effort
        self.accountFilter = accountFilter
        self.maxTaskClass = maxTaskClass
        self.dataClassCeiling = dataClassCeiling
        self.dataPolicy = dataPolicy
    }

    /// The suggested start profile (user decision D1): DeepSeek Flash via OpenCode for every part of
    /// a task, freely changeable. It is the paid Go-plan model the CLI really offers, not a free
    /// route (K5); the zero-retention record comes from the shipped OpenCode policy table, so a
    /// catalog that confirms nothing about the model still blocks it.
    public static let suggested = WorkerProfile(
        providerID: "opencode", modelID: "opencode-go/deepseek-v4.1-flash", effort: "default",
        accountFilter: .subscriptionOnly, maxTaskClass: .routine, dataClassCeiling: .unknown,
        dataPolicy: .zeroRetention,
    )

    /// The models this profile may run. Besides its own model it admits the documented OpenCode
    /// free→Go pair of the same provider family (ADR 0057 point 8): the free model and its Go
    /// fallback run on the same fixed OpenCode account, so the fallback is not a cost escalation.
    /// The catalog and the project data still decide whether the chosen tier may start.
    public func admits(provider: String?, model: String?) -> Bool {
        guard let provider, let model else { return false }
        if confirms(provider: provider, model: model) {
            return true
        }
        guard providerID.lowercased() == "opencode" else { return false }
        // Provider and model belong together: `opencode/` is the free Zen route only with `-free`;
        // `opencode-go/` is the Go plan. The paid Zen model `opencode/deepseek-v4.1-flash` is neither
        // and must never pass as the free or the Go model (review 8, point 7).
        let target = (provider: provider.lowercased(), model: Self.bareModel(model, provider: provider.lowercased()))
        // The profile's own model may name the Go plan while the profile's provider ID says `opencode`;
        // the model prefix is the provider that really runs it.
        let ownProvider = ["opencode", "opencode-go"]
            .first { modelID.lowercased().hasPrefix($0 + "/") } ?? providerID.lowercased()
        let own = (provider: ownProvider, model: Self.bareModel(modelID, provider: ownProvider))
        if target == own {
            return true
        }
        switch own {
        case ("opencode-go", "deepseek-v4.1-flash"):
            return target == (provider: "opencode", model: "deepseek-v4.1-flash-free")
        case ("opencode", "deepseek-v4.1-flash-free"):
            return target == (provider: "opencode-go", model: "deepseek-v4.1-flash")
        default:
            return false
        }
    }

    /// `provider`/`id` or a bare `id` compares by its model part.
    public func confirms(provider: String?, model: String?) -> Bool {
        guard let provider, let model else { return false }
        let wanted = providerID.lowercased()
        guard provider.lowercased() == wanted else { return false }
        return Self.bareModel(model, provider: wanted) == Self.bareModel(modelID, provider: wanted)
    }

    public static func bareModel(_ model: String, provider: String) -> String {
        let lowered = model.lowercased()
        let prefix = provider + "/"
        return lowered.hasPrefix(prefix) ? String(lowered.dropFirst(prefix.count)) : lowered
    }
}

/// `low` < `medium` < `high`; an unknown or missing effort ranks above everything so it is refused
/// instead of starting quietly at a level nobody compared.
public enum WorkerEffortRank {
    public static func rank(_ effort: String?) -> Int {
        switch effort?.lowercased() {
        case "minimal", "none", "default": 0
        case "low": 1
        case "medium": 2
        case "high": 3
        default: 99
        }
    }
}
