import Foundation

extension OrchestrationPrompt {
    /// The user's standing instruction for every session heads each coordinator call, whichever
    /// provider runs it and whether its thread is new or resumed. It governs the texts the
    /// coordinator writes, not the answer's format: JSON keys and fixed values stay as specified.
    static func standingSection(_ instruction: String) -> String {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        return """
        Feste Anweisung des Nutzers für alle Sitzungen, auch für dich; sie gilt für jeden Text, den du \
        selbst schreibst (etwa summary, proposal, reply, userQuestion, Ziele und Nachrichten an Sitzungen). \
        Wörtliche Zitate in evidence, JSON-Schlüssel, festgelegte Werte und das Antwortformat bleiben \
        unverändert:
        BEGIN_STANDING_INSTRUCTION
        \(String(text.prefix(4000)))
        END_STANDING_INSTRUCTION

        """
    }

    /// The orchestrator's editable role file (D2b). It frames the role; the assessment instructions and
    /// the reply format that follow stay binding.
    static func roleSection(_ role: String?) -> String {
        let text = role?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { return "" }
        return """
        Deine Rolle (Rollendatei des Nutzers); Antwortformat und Bewertungsregeln unten bleiben verbindlich:
        BEGIN_ROLE
        \(text)
        END_ROLE

        """
    }
}

extension OrchestrationController {
    /// Role and standing instruction ahead of every coordinator prompt, like the standing instruction: the
    /// Claude coordinator runs each call without a session, and a context recovery retries on a new thread
    /// with this same prompt. Ceiling: about 400 tokens per call; a thread-aware runtime could send it once.
    func coordinatorPrompt(_ prompt: String) async -> String {
        await OrchestrationPrompt.roleSection(roleInstruction())
            + OrchestrationPrompt.standingSection(standingInstruction()) + prompt
    }
}
