/// Where an inbox answer goes, decided per question (TC#141, ADR 0065): its own question, named by its
/// request ID (the question's inbox event ID), takes it while open; closed, the answer goes as a note,
/// held only by the note rule every `cockpit_note` follows. An answer that waited for any newer question
/// deadlocked when that question itself waited for the answer.
public enum InboxAnswerRoute: Equatable, Sendable {
    /// Its own question is open: the answer is typed into it.
    case answer
    /// Its own question is no longer open: the answer goes to the session at once as a Cockpit message.
    case note
    /// Right after a start the inbox may still hold the question open before its tile was read again;
    /// the answer waits for that, never longer than the recognition grace.
    case awaitRecognition
    /// The session takes no note now, by the rule every `cockpit_note` follows: an input request of its
    /// own is open that would take the note as its answer (a Codex input wait, a dialog without the tile's
    /// own channel), or a reply of the user waits unsent. The answer waits for that request, never for a
    /// question that is only asked at a turn's end.
    case holdNote

    /// `listedAfterStart`: the inbox lists the question open within the recognition grace of a start.
    /// `notesHeld`: the session's note admission holds input now (the question center's note rule).
    public static func route(questionOpen: Bool, listedAfterStart: Bool, notesHeld: Bool) -> InboxAnswerRoute {
        if questionOpen {
            return .answer
        }
        if listedAfterStart {
            return .awaitRecognition
        }
        return notesHeld ? .holdNote : .note
    }

    public static let noteHeldText = "Die Session wartet in einer neueren Rückfrage auf Eingabe, die eine "
        + "Mitteilung als Antwort nähme; die Antwort geht als Mitteilung an die Session, sobald diese "
        + "beantwortet ist."
}
