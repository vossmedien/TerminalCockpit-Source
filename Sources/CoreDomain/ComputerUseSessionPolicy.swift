/// Legacy database payload retained only so existing session rows remain readable and lossless.
/// Codex owns current Computer Use configuration; this value has no runtime product semantics.
public enum ComputerUseSessionPolicy: String, CaseIterable, Codable, Equatable, Sendable {
    case off
    case ask
    case allowed

    public static func persisted(_ value: String?) -> Self {
        guard let value, let policy = Self(rawValue: value) else { return .off }
        return policy
    }
}
