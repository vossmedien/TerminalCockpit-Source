import Foundation

enum SpikeE2EScreen {
    static func isReady(_ text: String) -> Bool {
        let normalized = text.lowercased()
        return normalized.contains("openai codex")
            && (normalized.contains("model:") || normalized.contains("/model"))
    }

    static func isTrustPrompt(_ text: String, expectedWorkspaceName: String) -> Bool {
        let normalized = collapsedWhitespace(text)
        let tokens = Set(normalized.split(whereSeparator: { !$0.isLetter }).map(String.init))
        let isPrompt = normalized.contains("do you trust the contents of this directory")
            || normalized.contains("trust this directory")
            || normalized.contains("trust this project")
            || (tokens.contains("untrusted")
                && tokens.contains("directory")
                && tokens.contains("continue"))
        let compactText = text.lowercased().filter { !$0.isWhitespace }
        let compactWorkspace = expectedWorkspaceName.lowercased().filter { !$0.isWhitespace }
        return isPrompt && !compactWorkspace.isEmpty && compactText.contains(compactWorkspace)
    }

    static func isModelSwitcher(_ text: String) -> Bool {
        let normalized = text.lowercased()
        return normalized.contains("select model and effort")
            || normalized.contains("select model")
            || normalized.contains("choose a model")
    }

    private static func collapsedWhitespace(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}
