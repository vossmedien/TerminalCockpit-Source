import SessionFeature

/// The input checks omit dim suggestions, but keep the real placeholder. The full screen
/// determines the composer boundary before dim cells are removed: Codex's colored model/Fast
/// footer is not dim, so treating all remaining text as a draft prevented guarded submission.
enum ClaudeInputScreen {
    static func merged(full: String, typed: String) -> String {
        let fullLines = full.components(separatedBy: "\n")
        let typedLines = typed.components(separatedBy: "\n")
        // Two reads of a screen that changed in between: the full one keeps the structure right.
        guard fullLines.count == typedLines.count else { return full }
        // Share the visible row boundary used by terminal editing, including Claude's rule
        // and Codex's blank row before its footer. Internal blank draft rows remain intact.
        let composerEnd = TerminalInputEditGate.inputRows(in: fullLines)?.upperBound ?? fullLines.count
        return zip(fullLines, typedLines).prefix(composerEnd).map { fullLine, typedLine in
            let trimmed = fullLine.trimmingCharacters(in: .whitespaces)
            if ClaudeInputBox.isInputEnd(trimmed) {
                return fullLine
            }
            guard let marker = trimmed.first, marker == "❯" || marker == "›" else { return typedLine }
            let content = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            if ClaudeInputBox.isPlaceholder([content]) {
                return fullLine
            }
            let typedContent = typedLine.trimmingCharacters(in: .whitespaces)
            return typedContent.first == marker ? typedLine : "\(marker) \(typedContent)"
        }.joined(separator: "\n")
    }
}

extension TerminalLifecycleController {
    /// See `ClaudeInputScreen`.
    var liveInputScreenText: String {
        ClaudeInputScreen.merged(full: liveScreenText, typed: liveTypedScreenText)
    }
}
