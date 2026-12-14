import CoreDomain
import Foundation

/// Remembers the approval YOLO just pressed per session, so a dialog still on screen is not
/// answered twice and the key does not end up in the next prompt.
@MainActor
enum CockpitYoloApprovals {
    static var pressed: [SessionID: (context: String, at: Date)] = [:]
    static let settle: TimeInterval = 20

    static func canPress(_ question: CockpitQuestion, now: Date = Date()) -> Bool {
        guard let last = pressed[question.sessionID], last.context == question.choiceContext else { return true }
        return now.timeIntervalSince(last.at) >= settle
    }

    static func notePressed(_ question: CockpitQuestion, now: Date = Date()) {
        pressed[question.sessionID] = (question.choiceContext, now)
    }

    static func shouldPress(_ question: CockpitQuestion, now: Date = Date()) -> Bool {
        guard canPress(question, now: now) else { return false }
        notePressed(question, now: now)
        return true
    }
}

/// A question the agent asks the user through its own question tool: Claude's AskUserQuestion,
/// OpenCode's `question`, Codex's input request. Its answer is the user's decision, so neither YOLO
/// nor Jev ever gives it, whatever its options say and in whatever language: a first option "Ja"
/// made it look like a tool approval and YOLO answered it (OpenCode worker, 17.11.2026). Told apart
/// by where the question comes from and by the form the CLI draws around it, never by its words.
enum AgentQuestionForm {
    /// The question came from an agent's question tool, or its selection sits in such a form.
    static func asks(_ question: CockpitQuestion) -> Bool {
        if case .codexAsync = question.route {
            return true
        }
        // Claude's AskUserQuestion: the transcript declares the dialog, and its "Type something" row
        // is a free-text option no tool approval has.
        if question.dialog != nil || question.freeTextChoice != nil {
            return true
        }
        return shows(question.choiceContext)
    }

    /// Whether YOLO and Jev must leave the question to the user: an agent asks it, or the session's
    /// screen shows an agent's question form. A typed "ja" plus Return would submit the form's
    /// highlighted option, so this holds for typed answers as much as for pressed options.
    static func leavesToUser(_ question: CockpitQuestion, screen: String?) -> Bool {
        asks(question) || screen.map(shows) == true
    }

    /// The screen shows an agent's question form at its bottom: Codex's input request ("Question 1/2
    /// …"), or a list whose own rows (from its first option down) carry the form: Claude's "Type
    /// something.", "Chat about this" or "Submit answers" rows or "Enter to select ·" footer, OpenCode's
    /// "Type your own answer" row or "enter submit … esc dismiss" footer. Rows above the list (a diff,
    /// output) do not count: an edit approval quoting these words is still an approval.
    static func shows(_ screen: String) -> Bool {
        guard !screen.isEmpty else { return false }
        if TerminalChoiceParser.codexInputStep(in: screen) != nil {
            return true
        }
        let rows = screen.split(separator: "\n")
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " │┃")) }
            .filter { !$0.isEmpty }.suffix(40)
        // A dialog taller than the tile shows only its bottom rows; a narrow tile wraps its footer.
        if rows.suffix(3).contains(where: { isAgentRow($0) || isFooter($0) }) {
            return true
        }
        guard let first = rows.lastIndex(where: isFirstOption) else { return false }
        return rows[first...].contains { isAgentRow($0) || isFooter($0) }
    }

    private static func isFirstOption(_ row: String) -> Bool {
        row.range(of: #"^[❯›>]?\s*1\.\s"#, options: .regularExpression) != nil
    }

    /// A numbered row only an agent's question has: the option for the user's own words (Claude's
    /// "Type something.", OpenCode's "Type your own answer"), Claude's "Chat about this", or the
    /// "Submit answers" of Claude's review page before a dialog with several questions goes out.
    private static func isAgentRow(_ row: String) -> Bool {
        row.range(
            of: #"^[❯›>]?\s*\d{1,2}\.\s+(Type something\.?|Type your own answer|Chat about this|Submit answers)\s*$"#,
            options: .regularExpression,
        ) != nil
    }

    private static func isFooter(_ row: String) -> Bool {
        row.hasPrefix("Enter to select ·") || (row.contains("enter submit") && row.contains("esc dismiss"))
    }
}
