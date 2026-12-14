import Foundation

/// The native Codex error immediately above its composer, not a quoted project/API failure.
/// Official message shapes: openai/codex codex-rs/protocol/src/error.rs, UsageLimitReachedError.
enum CodexUsageLimitNotice {
    static func isCurrent(in screen: String) -> Bool {
        guard let message = currentError(in: screen) else { return false }
        return message.hasPrefix("you've hit your usage limit.")
            || message.hasPrefix("you've hit your usage limit for ")
            || message.hasPrefix("your workspace is out of credits.")
            || message.hasPrefix("you hit your spend cap set ")
    }

    /// The provider refused the turn for lack of credit on an account billed per use (TC#70): DeepSeek's
    /// "unexpected status 402 Payment Required: Insufficient Balance", an OpenAI API key's
    /// `insufficient_quota` ("Quota exceeded. Check your plan and billing details."), Anthropic's
    /// "Credit balance is too low". No limit: nothing resets it (ADR 0055 point 21).
    static func isCreditRefusal(in screen: String) -> Bool {
        guard let message = currentError(in: screen) else { return false }
        return message.hasPrefix("unexpected status 402") || creditMarkers.contains { message.contains($0) }
    }

    private static let creditMarkers = [
        "insufficient balance", "insufficient_quota", "quota exceeded. check your plan and billing",
        "exceeded your current quota", "credit balance is too low",
    ]

    /// The text of the error block directly above the composer, lowercased; nil while a turn runs or
    /// when later output follows the error.
    private static func currentError(in screen: String) -> String? {
        guard !screen.localizedCaseInsensitiveContains("esc to interrupt") else { return nil }
        let lines = screen.components(separatedBy: .newlines).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard let composer = lines.lastIndex(where: { $0.hasPrefix("›") }),
              let error = lines[..<composer].lastIndex(where: { $0.hasPrefix("■ ") }),
              composer - error <= 12 else { return nil }
        let block = lines[error ..< composer]
        guard !block.dropFirst().contains(where: {
            $0.hasPrefix("• ") || $0.hasPrefix("■ ") || $0.contains("Worked for ") || $0.contains("```")
        }) else { return nil }
        return String(block.joined(separator: " ").dropFirst(2).lowercased())
    }
}
