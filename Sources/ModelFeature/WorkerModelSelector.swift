import CoreDomain
import Foundation

/// What a delegation may use. `cheaperBeyondMechanical` is the one data switch of the user's
/// policy (17.10.2026): until D5 measures cost and acceptance, models below `strong` serve
/// `mechanical` work only.
public struct WorkerModelPolicy: Equatable, Sendable {
    public var cheaperBeyondMechanical: Bool
    /// Customer projects never get free models (ADR 0039).
    public var isCustomerProject: Bool
    /// The classes free models may serve at all.
    public var freeClasses: Set<String>
    /// A provider the request named; nil: every provider.
    public var provider: String?
    /// The caller's configuration names Claude's top family itself (a coordinator configured on Fable),
    /// so the register may rank it; otherwise it never picks it (`WorkerModelSelector.namedOnly`).
    public var topNamed = false

    public init(
        cheaperBeyondMechanical: Bool, isCustomerProject: Bool, freeClasses: Set<String>, provider: String? = nil,
    ) {
        self.cheaperBeyondMechanical = cheaperBeyondMechanical
        self.isCustomerProject = isCustomerProject
        self.freeClasses = freeClasses
        self.provider = provider
    }
}

/// One worker's model, effort and account, and why.
public struct WorkerModelChoice: Equatable, Sendable {
    public let model: RegistryModel
    public let account: AccountID
    public let accountAlias: String
    public let effort: String
    public let tier: ModelCapabilityTier
    public let value: Double
    /// The account's confirmed rest and its switch threshold, for the start receipt.
    public var remaining: Double?
    public var threshold: Double = 0
}

public struct WorkerModelDecision: Equatable, Sendable {
    public let choice: WorkerModelChoice?
    /// One compact line: class, required tier, the choice and the candidates set aside.
    public let log: String
}

/// The model with the best value per quota whose tier suffices for the class. Value rises with
/// tiers above the requirement only where the class profits (fully for `demanding`, so a top model
/// wins there while its quota lasts) and falls with the tier's quota cost and a thin rest.
/// Ceiling: tier costs are relative weights, not prices; D5 measurements should replace them.
public enum WorkerModelSelector {
    static let tierCost: [ModelCapabilityTier: Double] = [.light: 1, .standard: 2, .strong: 3, .top: 4]
    static let freeCost = 0.5
    static let gain: [DelegationTaskClass: Double] = [.mechanical: 0, .routine: 0.25, .demanding: 1]
    static let classEffort: [DelegationTaskClass: String] = [
        .mechanical: "medium", .routine: "medium", .demanding: "high",
    ]
    /// Headroom at which quota no longer lowers the value, in percentage points.
    static let comfortableHeadroom = 25.0

    public static func requiredTier(_ taskClass: DelegationTaskClass, policy: WorkerModelPolicy)
        -> ModelCapabilityTier {
        switch taskClass {
        case .mechanical: .light
        case .routine: policy.cheaperBeyondMechanical ? .standard : .strong
        case .demanding: .strong
        }
    }

    public static func choose(
        _ taskClass: DelegationTaskClass, models: [RegistryModel], accounts: [RegistryAccount],
        learning: ModelCapabilityLearning, policy: WorkerModelPolicy, preferred: Set<AccountID> = [], now: Date,
    ) -> WorkerModelDecision {
        let required = requiredTier(taskClass, policy: policy)
        var notes: [String] = []
        var choices: [WorkerModelChoice] = []
        for model in models where policy.provider.map({ $0 == model.provider }) ?? true {
            let tier = learning.tier(model)
            guard tier >= required else { continue }
            if taskClass == .demanding, model.priorTier < .strong {
                continue
            }
            if !policy.topNamed, namedOnly(model) {
                notes.append("\(model.key): nur mit model_reason")
                continue
            }
            if let refusal = freeRefusal(model, taskClass: taskClass, policy: policy) {
                notes.append("\(model.key): \(refusal)")
                continue
            }
            let own = accounts.filter { $0.provider == model.provider && $0.models.contains(model.id) }
            guard let best = AccountBalancer.rank(own, model: model.id, preferred: preferred, now: now).first else {
                notes.append("\(model.key): \(unavailable(own, model: model.id, now: now))")
                continue
            }
            let worth = value(model, tier: tier, required: required, taskClass: taskClass, best: best)
            choices.append(.init(
                model: model, account: best.account.id, accountAlias: best.account.alias,
                effort: effort(for: model, taskClass), tier: tier, value: worth,
                remaining: best.remaining, threshold: best.account.switchThresholdPercent,
            ))
        }
        let ranked = choices.sorted { lhs, rhs in
            lhs.value != rhs.value ? lhs.value > rhs.value : precedes(lhs.model, rhs.model)
        }
        return .init(choice: ranked.first, log: log(taskClass, required: required, ranked: ranked, notes: notes))
    }

    /// Claude's top family (Fable) runs only where a delegation names it with `model_reason`, never by
    /// the register (user rule 23.11.2026, TC#155: Opus the default, Fable an explained exception).
    /// Name-based through the prior, so a learned tier neither lifts Opus out nor lets Fable back in;
    /// other providers' top models stay eligible.
    public static func namedOnly(_ model: RegistryModel) -> Bool {
        model.provider == "claude"
            && ModelCapabilityPrior.tier(id: model.id, name: model.displayName, isDefault: false, isFree: false) == .top
    }

    /// The order at equal value: provider and family, within one family the newer version first
    /// ("claude-fable-5-2" before "claude-fable-5-1"), then the key, so the result stays stable.
    public static func precedes(_ lhs: RegistryModel, _ rhs: RegistryModel) -> Bool {
        let (left, right) = (versioned(lhs), versioned(rhs))
        if (lhs.provider, left.family) != (rhs.provider, right.family) {
            return (lhs.provider, left.family) < (rhs.provider, right.family)
        }
        if left.version != right.version {
            return right.version.lexicographicallyPrecedes(left.version)
        }
        return lhs.key < rhs.key
    }

    /// "claude-opus-5-5[1m]" → family "claude-opus", version [5, 5]; a context suffix is no version.
    /// "deepseek-v4" → "deepseek" [4]; "gpt-4o" → "gpt-o" [4], its letters stay part of the family.
    static func versioned(_ model: RegistryModel) -> (family: String, version: [Int]) {
        let id = model.id.split(separator: "[").first.map(String.init) ?? model.id
        var (family, version) = ([String](), [Int]())
        for part in id.lowercased().split(whereSeparator: { $0 == "-" || $0 == "." || $0 == "/" }) {
            let marked = part.first == "v" && part.count > 1 && part.dropFirst().allSatisfy(\.isNumber)
            let digits = (marked ? part.dropFirst() : part).prefix(while: \.isNumber)
            let rest = (marked ? part.dropFirst() : part).dropFirst(digits.count)
            if let number = Int(digits) {
                version.append(number)
            }
            if !rest.isEmpty || digits.isEmpty {
                family.append(digits.isEmpty ? String(part) : String(rest))
            }
        }
        return (family.joined(separator: "-"), version)
    }

    static func value(
        _ model: RegistryModel, tier: ModelCapabilityTier, required: ModelCapabilityTier,
        taskClass: DelegationTaskClass, best: AccountBalancer.Ranked,
    ) -> Double {
        let benefit = 1 + (gain[taskClass] ?? 0) * Double(tier.rawValue - required.rawValue)
        // Cost tracks the model's real prior tier, not a promoted capability tier, so a reliable
        // standard model (e.g. Sonnet promoted by routine wins) stays cheaper than Opus.
        let cost = model.isFree ? freeCost : tierCost[model.priorTier] ?? tierCost[tier] ?? 1
        let quota: Double = if model.isFree || best.standing == .expiringSoon {
            1
        } else if let headroom = best.headroom {
            max(min(headroom / comfortableHeadroom, 1), 0.1)
        } else {
            0.5
        }
        return (benefit / cost * quota * 1000).rounded() / 1000
    }

    static func effort(for model: RegistryModel, _ taskClass: DelegationTaskClass) -> String {
        let wanted = classEffort[taskClass] ?? "medium"
        if model.efforts.isEmpty || model.efforts.contains(wanted) {
            return wanted
        }
        return model.defaultEffort ?? model.efforts.first ?? wanted
    }

    private static func freeRefusal(
        _ model: RegistryModel, taskClass: DelegationTaskClass, policy: WorkerModelPolicy,
    ) -> String? {
        if policy.isCustomerProject, model.isFree || model.provider == "opencode" {
            return "Kundenprojekt"
        }
        guard model.isFree else { return nil }
        if !policy.freeClasses.contains(taskClass.rawValue) {
            return "Klasse nicht freigegeben"
        }
        return model.dataPolicy.map { $0 == .unknown } ?? true ? "Datenschutz unbekannt" : nil
    }

    private static func unavailable(_ accounts: [RegistryAccount], model: String, now: Date) -> String {
        guard !accounts.isEmpty else { return "kein Konto mit diesem Modell" }
        let open = accounts.filter { !$0.isAPI && ModelAvailability.isAvailable($0, model: model, now: now) }
        let spared = open.filter { ModelAvailability.isAtSwitchThreshold($0, model: model, now: now) }
        if !spared.isEmpty, spared.count == open.count {
            return "alle Konten an der Wechselschwelle (" + spared.map(\.alias).joined(separator: ", ") + ")"
        }
        let resets = accounts.compactMap { ModelAvailability.exhaustedUntil($0, model: model, now: now) }
        guard let reset = resets.min(), reset != .distantFuture else { return "kein Konto frei" }
        return "erschöpft bis " + reset.formatted(.iso8601)
    }

    private static func log(
        _ taskClass: DelegationTaskClass, required: ModelCapabilityTier, ranked: [WorkerModelChoice], notes: [String],
    ) -> String {
        let head = "class \(taskClass.rawValue) needs \(required)"
        let chosen = ranked.first.map {
            "chose \($0.model.key) on \($0.accountAlias) tier \($0.tier) value \($0.value) effort \($0.effort)"
        } ?? "no candidate"
        let others = ranked.dropFirst().prefix(5).map { "\($0.model.key) \($0.value)" } + notes.prefix(5)
        return ([head, chosen] + (others.isEmpty ? [] : ["set aside: " + others.joined(separator: "; ")]))
            .joined(separator: " | ")
    }
}
