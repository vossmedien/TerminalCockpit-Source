/// Questions to the user come as a choice wherever the provider offers one, so the Cockpit can show
/// them as buttons on the Mac and the iPhone. One rule for all providers (ADR 0025); each sentence
/// names its CLI's own tool and falls back to a numbered list that `QuestionTextChoices` reads.
public enum SessionUserQuestions {
    /// For a Claude tile's `--append-system-prompt`. AskUserQuestion adds its own free-text option.
    public static let claudeInstruction = """
    Brauchst du vom Nutzer eine Entscheidung oder Antwort, stelle die Rückfrage immer als Auswahl: mit dem \
    Werkzeug AskUserQuestion und 2–4 knappen Optionen, die empfohlene zuerst; eine eigene Antwort („Andere“) \
    bietet das Werkzeug selbst an. Steht es nicht zur Verfügung, schließe die Rückfrage mit einer \
    nummerierten Optionsliste (1., 2., …).
    """

    /// For a Codex thread's developer instructions. Codex 0.162.1 offers `request_user_input_async`
    /// ("When available"; the Cockpit shows its options natively); the blocking `request_user_input`
    /// stays off outside plan mode (`default_mode_request_user_input`, under development).
    public static let codexInstruction = """
    Brauchst du vom Nutzer eine Entscheidung oder Antwort, stelle die Rückfrage immer als Auswahl: mit dem \
    Werkzeug request_user_input_async, sofern verfügbar, und 2–4 knappen Optionen, die empfohlene zuerst; \
    Freitext bietet die Oberfläche selbst an, also keine Option „Andere“. Sonst schließe die Rückfrage mit \
    einer nummerierten Optionsliste (1., 2., …).
    """

    /// A new Codex thread's developer instructions with the question rule after them.
    public static func codexInstructions(_ instructions: String) -> String {
        instructions.isEmpty ? codexInstruction : instructions + "\n\n" + codexInstruction
    }
}
