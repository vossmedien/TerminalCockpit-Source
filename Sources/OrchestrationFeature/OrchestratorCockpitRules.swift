import Foundation

/// What belongs to the Cockpit itself and never goes to a project session as a message: on
/// 29.09.2026 "Jev briefen" ended as a brief typed into an unrelated project whose own model is
/// also called Jev (ADR 0027).
enum OrchestratorCockpitRules {
    static let text = """
    {"aktion": "jev_einstellen", "jev": {"aktiv": true, "eingreifen": true, \
    "stellen": ["questionKind", "sessionState", "responder", "turnEnd", "approval"], \
    "projekte_hinzu": ["Projekttitel"], "projekte_weg": ["Projekttitel"]}}
    jev_einstellen ändert Jev, die Entscheidungsinstanz des Cockpits: aktiv schaltet Jev ein oder aus, \
    eingreifen true lässt Jev bei den genannten stellen (sonst den gewählten, sonst allen) live handeln statt \
    nur im Schatten, false zurück in den Schatten; Projekte über ihren Titel. Nur auf ausdrücklichen \
    Nutzerauftrag im direkten Chat; Notaus, Schwellen und Limits bleiben in den Einstellungen.
    Jev, Cockpit-Einstellungen, dein eigenes Verhalten als Orchestrator und Modellrichtlinien sind \
    Cockpit-intern: dafür nimmst du Cockpit-Aktionen oder fragst den Nutzer, nie nachricht oder goal_setzen \
    an eine Session. Gleichnamiges in einem Projekt (etwa ein Modell namens Jev) ist etwas anderes. \
    nachricht und goal_setzen gehen nur an Sessions, deren Projekt der Auftrag betrifft und die der Nutzer \
    benennt oder die ihn gefragt haben; sitzung_starten ohne verknüpfte Session nur in einem Projekt, das der \
    Nutzer nennt. Im Zweifel fragst du den Nutzer, statt zu senden. Hat das Cockpit eine solche Aktion mit \
    einer Rückfrage abgewiesen und bejaht der Nutzer sie, wiederholst du genau diese Aktion einmal.
    Verlangt der Nutzer eine neue oder eigene Session (auch für eine zusammenhängende Aufgabe in einem \
    anderen Projekt), startest du sie mit session_starten im genannten Projekt; nie stattdessen nachricht \
    oder goal_setzen an eine dort laufende Session. Das Cockpit weist solche Sendungen ab.
    """
}
