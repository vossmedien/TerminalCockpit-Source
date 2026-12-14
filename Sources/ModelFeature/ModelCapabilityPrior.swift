import Foundation

/// The first capability tier of a model, from what its catalog says: the family word in its ID or
/// name, whether the provider marks it as its default, whether it is free (then at most `standard`)
/// and the context hint in its ID. Ceiling: names, not benchmarks; `ModelCapabilityLearning` moves
/// the tier from measured acceptance, and an unknown family starts as `standard` (a provider
/// default as `strong`).
public enum ModelCapabilityPrior {
    /// Family words as whole tokens of the ID or name. Data, not a model list: a new model of a
    /// known family is placed without a code change.
    public static let families: [String: ModelCapabilityTier] = [
        "astra": .top, "ultra": .top, "fable": .top,
        "opus": .strong, "sol": .strong, "reasoner": .strong, "pro": .strong, "neon": .strong,
        "sonnet": .standard, "chat": .standard, "carbon": .standard,
        "haiku": .light, "luna": .light, "mini": .light, "nano": .light, "flash": .light, "lite": .light,
        "hydrogen": .light,
    ]

    public static func tier(id: String, name: String, isDefault: Bool, isFree: Bool) -> ModelCapabilityTier {
        let known = (tokens(id) + tokens(name)).compactMap { families[$0] }
        // A free model never starts above `standard`: its host and limits are not ours.
        if isFree {
            return min(known.max() ?? .standard, .standard)
        }
        if let highest = known.max() {
            return highest
        }
        return isDefault ? .strong : .standard
    }

    /// "claude-opus-5-5[1m]" says 1M context; other catalogs name none.
    public static func contextWindow(id: String) -> Int? {
        id.lowercased().hasSuffix("[1m]") ? 1_000_000 : nil
    }

    static func tokens(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter }.map(String.init)
    }
}
