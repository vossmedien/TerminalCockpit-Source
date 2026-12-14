import CoreDomain
import Foundation

/// What every account card and `cockpit_accounts` show beside quota and reserve (user request
/// 21.11.2026): the plan, when the login ends, the next quota reset and the subscription end the user
/// keeps by hand. Everything comes from the providers' own reports; billing pages are never fetched.
struct AccountPlanFacts: Equatable {
    enum Provider: String, Equatable {
        case claude, codex, openCode, antigravity, api

        var runtimeProvider: RuntimeProviderID? {
            switch self {
            case .claude: .claude
            case .codex: .codex
            case .openCode: .openCode
            case .antigravity: .antigravity
            case .api: nil
            }
        }
    }

    var provider: Provider
    /// The plan as the provider names it (`subscriptionType`, `planType`, the usage report's plan); nil
    /// when unknown. Ignored for `.api`, which has no plan.
    var rawPlan: String?
    var loginExpiresAt: Date?
    var nextResetAt: Date?
    var subscriptionEndsAt: Date?

    init(
        provider: Provider, rawPlan: String? = nil, loginExpiresAt: Date? = nil, nextResetAt: Date? = nil,
        subscriptionEndsAt: Date? = nil,
    ) {
        self.provider = provider
        self.rawPlan = rawPlan
        self.loginExpiresAt = loginExpiresAt
        self.nextResetAt = nextResetAt
        self.subscriptionEndsAt = subscriptionEndsAt
    }

    /// The plan's name alone, e.g. "Max", "Plus", "Go" or "API"; nil when the provider reported none.
    var plan: String? {
        provider == .api ? "API" : AccountPlanLabel.name(rawPlan)
    }

    /// The capsule's one text for every provider: "Claude Max", "Codex Plus", "OpenCode Go", "API".
    var capsuleTitle: String {
        if provider == .api {
            return "API"
        }
        guard let plan else {
            return String(localized: "\(providerName) · Plan unbekannt", bundle: .main)
        }
        return "\(providerName) \(plan)"
    }

    var providerName: String {
        guard let runtime = provider.runtimeProvider else { return "API" }
        let descriptor = RuntimeProviderDescriptor.resolved(runtime)
        return runtime == .antigravity ? descriptor.pickerLabel : descriptor.shortLabel
    }

    /// The earliest reset still ahead of `now`; a past reset says nothing about the next one.
    static func nextReset(_ resets: [Date?], now: Date) -> Date? {
        resets.compactMap(\.self).filter { $0 > now }.min()
    }
}

/// One spelling of plan names across providers: Claude's `subscriptionType` ("max", "claude_max"),
/// Codex' `planType` ("plus", "chatgpt_pro") and the usage report's plan become "Max", "Pro", "Plus".
enum AccountPlanLabel {
    private static let known: [String: String] = [
        "free": "Free", "go": "Go", "plus": "Plus", "pro": "Pro", "max": "Max", "team": "Team",
        "business": "Business", "enterprise": "Enterprise", "edu": "Edu", "education": "Edu", "zen": "Zen",
    ]
    private static let vendorPrefixes = ["claude", "chatgpt", "openai", "opencode", "anthropic"]

    static func name(_ raw: String?) -> String? {
        let words = (raw ?? "").lowercased()
            .split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == " " }).map(String.init)
        let meaningful = words.count > 1 && vendorPrefixes.contains(words[0]) ? Array(words.dropFirst()) : words
        guard !meaningful.isEmpty else { return nil }
        return meaningful.map { known[$0] ?? $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}
