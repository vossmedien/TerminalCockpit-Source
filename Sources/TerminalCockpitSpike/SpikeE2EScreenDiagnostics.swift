import Foundation

struct SpikeE2EScreenDiagnostics: Codable, Equatable, Sendable {
    let characterCount: Int
    let lineCount: Int
    let visibleLineCount: Int
    let maximumVisibleLineLength: Int
    let asciiLetterCount: Int
    let digitCount: Int
    let boxDrawingCount: Int
    let hasVisibleText: Bool
    let containsCodex: Bool
    let containsOpenAI: Bool
    let containsVersion: Bool
    let containsModelHint: Bool
    let containsTrustPrompt: Bool
    let containsLoginHint: Bool
    let containsMCPHint: Bool
    let containsProgressHint: Bool
    let containsErrorHint: Bool
    let containsInputHint: Bool
    let matchedSafeHints: [String]
    let containsTestASCII: Bool
    let containsTestGreeting: Bool
    let containsTestSecondUnicode: Bool
    let containsPastePlaceholder: Bool

    static func inspect(_ text: String, expectedWorkspaceName: String) -> Self {
        let normalized = text.lowercased()
        let tokens = Set(normalized.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let safeHints = matchedSafeHints(in: tokens)
        let visibleLines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let scalars = text.unicodeScalars
        return Self(
            characterCount: text.count,
            lineCount: text.split(separator: "\n", omittingEmptySubsequences: false).count,
            visibleLineCount: visibleLines.count,
            maximumVisibleLineLength: visibleLines.map(\.count).max() ?? 0,
            asciiLetterCount: scalars.count { (65 ... 90).contains($0.value) || (97 ... 122).contains($0.value) },
            digitCount: scalars.count { (48 ... 57).contains($0.value) },
            boxDrawingCount: scalars.count { (0x2500 ... 0x257F).contains($0.value) },
            hasVisibleText: text.contains(where: { !$0.isWhitespace }),
            containsCodex: normalized.contains("codex"),
            containsOpenAI: normalized.contains("openai"),
            containsVersion: normalized.contains("0.146.1"),
            containsModelHint: normalized.contains("model") || normalized.contains("/model"),
            containsTrustPrompt: SpikeE2EScreen.isTrustPrompt(
                text,
                expectedWorkspaceName: expectedWorkspaceName,
            ),
            containsLoginHint: normalized.contains("sign in") || normalized.contains("login"),
            containsMCPHint: normalized.contains("mcp"),
            containsProgressHint: ["starting", "loading", "working", "connecting"]
                .contains(where: normalized.contains),
            containsErrorHint: ["error", "failed", "warning"]
                .contains(where: normalized.contains),
            containsInputHint: ["press enter", "press return", "esc", "ctrl"]
                .contains(where: normalized.contains),
            matchedSafeHints: safeHints,
            containsTestASCII: text.contains("TC_E2E_01461"),
            containsTestGreeting: text.contains("Grüße"),
            containsTestSecondUnicode: text.contains("José"),
            containsPastePlaceholder: normalized.contains("pasted text")
                || normalized.contains("pasted content"),
        )
    }

    private static func matchedSafeHints(in tokens: Set<String>) -> [String] {
        [
            "starting", "loading", "working", "connecting", "waiting", "initializing",
            "press", "enter", "return", "escape", "esc", "ctrl", "interrupt",
            "update", "plugin", "server", "retry", "config", "directory", "project",
            "context", "tool", "resume", "session", "conversation", "experimental",
            "warning", "error", "failed", "trust", "untrusted", "continue",
            "model", "codex", "openai",
        ].filter(tokens.contains)
    }
}
