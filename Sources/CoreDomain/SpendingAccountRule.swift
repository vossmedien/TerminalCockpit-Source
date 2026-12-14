/// Which account a saving-mode start may use. The rule is pure, so the gate's mapping is testable
/// without a running view: passing `false` here for OpenCode once refused every OpenCode start
/// (review 5, blocker 1).
public enum SpendingAccountRule {
    /// A subscription account is never billed per use.
    ///
    /// OpenCode accounts are never billed per use either: the free Zen models cost nothing and the
    /// Go plan is a subscription. The profile's `subscriptionOnly` filter therefore admits it.
    /// Every other provider's account carries its own API flag; an unknown flag counts as a
    /// subscription, as before.
    public static func isSubscription(provider: String?, accountIsAPI: Bool?) -> Bool {
        guard provider?.lowercased() != "opencode" else { return true }
        return accountIsAPI != true
    }
}
