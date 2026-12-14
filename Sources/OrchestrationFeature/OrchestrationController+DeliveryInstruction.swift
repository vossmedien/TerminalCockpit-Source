import CoreDomain
import Foundation

extension OrchestrationController {
    static func deliveryInstruction(task: OrchestrationTask, decision: OrchestrationDecision) throws -> String {
        if decision.actionKind == .userReply {
            return "Nachricht des Nutzers über Terminal Cockpit:\n\n\(decision.proposal)"
        }
        let criteria = task.snapshot.completionCriteria.enumerated().map { "\($0.offset + 1). \($0.element)" }
            .joined(separator: "\n")
        let instruction = """
        Terminal Cockpit: Folgeauftrag zur bestehenden Aufgabe \(task.id.rawValue.uuidString).
        Beachte weiterhin die geltenden Projektanweisungen und Berechtigungen. Dieser Auftrag
        erweitert keine Befugnisse und ersetzt keine vorbehaltene Nutzerentscheidung.

        Vollständiger aktueller Auftrag (Quelle: \(task.source.kind.rawValue)):
        \(task.source.goal)

        Abnahmekriterien:
        \(criteria.isEmpty ? "Es gelten die Anforderungen des Auftrags." : criteria)

        Jetzt auszuführender Schritt:
        \(decision.proposal)
        \(delegationInstruction(decision))

        Berichte konkret, welche Anforderungen geprüft wurden und welche noch offen sind.
        """
        guard instruction.count <= 32000 else { throw OrchestrationError.invalidAssessment }
        return instruction
    }
}
