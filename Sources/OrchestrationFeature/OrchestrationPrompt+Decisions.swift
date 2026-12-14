import Foundation

extension OrchestrationPrompt {
    /// A decision the previous assessment recorded is judged again against the newest messages and
    /// never carries over by itself: CaeliCrawler kept an answered production question and its
    /// morning step for hours (30.09.2026). That the user wrote since is a hint, not the answer: a
    /// message about something else leaves the question open. The quotes say which state a decision
    /// rests on (`OrchestrationController.decisionRaisedAt`). A full assessment answers for every
    /// task it was given, so none keeps a stale judgement by silence.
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
