import CodexAPI
import Foundation

/// The first message of a Claude session that takes over a Codex session's work.
enum ClaudeHandoffPrompt {
    static func render(sessionTitle: String, context: CodexHandoffContext, from provider: String = "Codex") -> String {
        var parts = [
            """
            Du übernimmst die Arbeit der \(provider)-Session „\(sessionTitle)“ in diesem Projekt. \
            Ab jetzt arbeitest nur du daran. Prüfe den aktuellen Stand im Repository selbst und setze \
            die Arbeit fort, bis das Ziel erreicht ist.
            """,
        ]
        if let goal = context.goal?.trimmingCharacters(in: .whitespacesAndNewlines), !goal.isEmpty {
            parts.append("Ziel:\n\(goal)")
        }
        if let plan = context.lastPlan?.trimmingCharacters(in: .whitespacesAndNewlines), !plan.isEmpty {
            parts.append("Letzter Plan:\n\(plan)")
        }
        if !context.visibleHistory.isEmpty {
            let omitted = context.omittedMessageCount > 0
                ? " (\(context.omittedMessageCount) ältere Nachrichten ausgelassen)" : ""
            let history = context.visibleHistory.map { message in
                "\(message.role == .user ? "Nutzer" : provider): \(message.text)"
            }
            parts.append("Letzter Verlauf\(omitted):\n" + history.joined(separator: "\n\n"))
        }
        return parts.joined(separator: "\n\n")
    }
}
