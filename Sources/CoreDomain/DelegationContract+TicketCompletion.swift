public extension DelegationContract {
    static let completesTicketField = "true: Ticket ganz erledigt (E2E belegt), für diesen Commit; sonst "
        + "Teilauftrag (wie „Ticket-Abschluss: ja“)"
    static let ticketCompletionInstruction = "Erledigt der Auftrag sein Board-Ticket ganz (Ticket-E2E-Schritt "
        + "belegt), melde completes_ticket: true (oder die Zeile „Ticket-Abschluss: ja“); ohne das gilt er als "
        + "Teilauftrag und das Ticket bleibt in seiner Spalte."
}
