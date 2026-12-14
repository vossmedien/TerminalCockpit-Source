/// Identifies the account's configured usage source, without storing credentials.
public enum AccountUsageProvider: String, Codable, Equatable, Sendable {
    case codex
    case deepseek
    case xai
}
