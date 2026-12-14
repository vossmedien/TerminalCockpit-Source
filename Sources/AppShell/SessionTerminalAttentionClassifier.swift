import Foundation

enum SessionTerminalAttentionClassifier {
    static func isTrustPrompt(_ text: String, expectedWorkingDirectory: String) -> Bool {
        let lowercased = text.lowercased()
        guard lowercased.contains("trust") else { return false }
        let normalized = collapsedWhitespace(lowercased)
        let isPrompt = normalized.contains("do you trust the contents of this directory")
            || normalized.contains("trust this directory")
            || normalized.contains("trust this project")
            || (normalized.contains("untrusted") && normalized.contains("directory")
                && normalized.contains("continue") && trustFallbackTokensMatch(normalized))
        guard isPrompt else { return false }
        let workspaceName = URL(fileURLWithPath: expectedWorkingDirectory).lastPathComponent
        let compactText = lowercased.filter { !$0.isWhitespace }
        let compactWorkspace = workspaceName.lowercased().filter { !$0.isWhitespace }
        return isPrompt && !compactWorkspace.isEmpty && compactText.contains(compactWorkspace)
    }

    private static func collapsedWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func trustFallbackTokensMatch(_ text: String) -> Bool {
        let tokens = Set(text.split(whereSeparator: { !$0.isLetter }).map(String.init))
        return tokens.contains("untrusted") && tokens.contains("directory") && tokens.contains("continue")
    }
}
