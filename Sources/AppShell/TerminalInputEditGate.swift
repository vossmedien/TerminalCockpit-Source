import CoreDomain
import Foundation
import TerminalAPI

/// Finds the CLI's input box on the live screen, so Mac editing keys reach it only while the
/// caret stands in it: never in a dialog, a transcript row or an editor mode of the CLI.
enum TerminalInputEditGate {
    /// Codex shows these in an empty composer; Claude's examples are known to `ClaudeInputBox`.
    static let emptyComposerHints: Set = ["Ask Codex to do anything", "Ask a follow-up question"]

    @MainActor
    static func context(
        for caret: TerminalCaretSnapshot, sessionID: SessionID, profile: TerminalInputEditProfile?,
    ) -> TerminalInputEditContext? {
        guard !ClaudeDialogGuard.isOpen(sessionID, screen: caret.screen) else { return nil }
        return context(for: caret, profile: profile)
    }

    static func context(
        for caret: TerminalCaretSnapshot,
        profile: TerminalInputEditProfile?,
    ) -> TerminalInputEditContext? {
        guard let profile, !profile.commands.isEmpty,
              !ClaudeDialogGuard.isOpen(screen: caret.screen)
        else { return nil }
        let lines = caret.screen.components(separatedBy: "\n")
        guard !lines.contains(where: isEditorModeLine),
              let rows = inputRows(in: lines), rows.contains(caret.row)
        else { return nil }
        return TerminalInputEditContext(profile: profile, inputRows: rows, hasDraft: hasDraft(Array(lines[rows])))
    }

    /// The prompt row (the last row starting with ❯ or ›) and the rows below it that belong to
    /// the box: up to Claude's rule, or, where no rule follows (Codex), up to the blank row above
    /// the footer at the bottom of the screen.
    static func inputRows(in lines: [String]) -> Range<Int>? {
        guard let marker = lines.lastIndex(where: isPromptRow) else { return nil }
        let trimmed = lines.map { $0.trimmingCharacters(in: .whitespaces) }
        if let rule = trimmed[(marker + 1)...].firstIndex(where: { $0.hasPrefix("─") }) {
            return marker ..< rule
        }
        guard let last = trimmed.lastIndex(where: { !$0.isEmpty }), last > marker else {
            return marker ..< marker + 1
        }
        var gap = last
        while gap > marker, !trimmed[gap].isEmpty {
            gap -= 1
        }
        return gap > marker ? marker ..< gap : marker ..< last + 1
    }

    private static func isPromptRow(_ line: String) -> Bool {
        line.drop { $0 == " " }.first.map(SessionOrchestratorMention.promptMarkers.contains) == true
    }

    /// Vim mode edits with its own keys; the indicator shows below the prompt.
    private static func isEditorModeLine(_ line: String) -> Bool {
        let row = line.trimmingCharacters(in: .whitespaces)
        return ["-- INSERT --", "-- NORMAL --", "-- VISUAL"].contains { row.hasPrefix($0) }
    }

    private static func hasDraft(_ rows: [String]) -> Bool {
        var input = rows.map { $0.trimmingCharacters(in: .whitespaces) }
        input[0] = String(input[0].dropFirst()).trimmingCharacters(in: .whitespaces)
        let text = input.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return !text.isEmpty && !ClaudeInputBox.isPlaceholder(input) && !emptyComposerHints.contains(text)
    }
}
