import Foundation

extension OrchestrationPrompt {
    static func decisionReviewSection(directChat: Bool) -> String {
        let everyTask = directChat ? "" : "\nLiefere für jede übergebene Aufgabe genau ein Finding."
        return """
        Offene Entscheidungen: previousAssessment belegt nicht, dass eine Entscheidung noch offen ist.
        Steht previousAssessment.status auf decisionRequired oder nennt previousAssessment.blocker eine
        Nutzerentscheidung, prüfe sie gegen die neuesten messages neu. Liegt context.lastUserTurnAt nach
        previousAssessment.decisionRaisedAt, hat der Nutzer seither geschrieben; ob das die Frage
        beantwortet, entscheidest du aus messages. Erledigt ist sie, wenn eine spätere Nutzernachricht
        sie beantwortet oder zurückzieht, wenn die Sitzung bestätigt, die Entscheidung erhalten zu
        haben (auch von einer anderen Sitzung übermittelt), oder wenn ihre letzte Nachricht sagt, dass
        sie vom Nutzer nichts mehr braucht. Dann ist status nicht decisionRequired und userQuestion null.
        Geht die spätere Nutzernachricht nicht auf die Frage ein, bleibt sie offen: zitiere in evidence
        die Frage und diese Nutzernachricht. Stellt die Sitzung nach der letzten Nutzernachricht eine
        Frage, zitiere genau diese Frage. summary beschreibt den neuesten Stand aus messages und
        übernimmt nie previousAssessment.step.\(everyTask)
        """
    }
}
