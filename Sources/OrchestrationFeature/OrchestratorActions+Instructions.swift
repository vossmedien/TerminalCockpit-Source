import Foundation

extension OrchestratorActions {
    static let projectCreationInstructions = """
    projekt_anlegen ist nur für einen direkten Nutzerauftrag. `pfad` ist ein genauer relativer Ordner \
    unter /Users/Shared/Projects. Nennt der Nutzer das Projekt oder überlässt \
    er dir die Namenswahl, wähle den passenden Kategorieordner und lege es ohne Rückfrage an. Fehlt \
    beides, frage nach dem Namen. Absolute Pfade, .. und Symlink-Ausbrüche \
    werden abgelehnt. Mit bestehend_registrieren: true darf ein bereits vorhandener exakter Ordner nur \
    registriert werden. Die Aktion überschreibt oder löscht nichts und startet keine Session. Ein \
    beauftragter anschließender Arbeitsauftrag braucht eine eigene session_starten-Aktion. Gib sie direkt \
    nach projekt_anlegen im selben Aktionsblock mit dem gewählten Projektnamen an; das Cockpit führt sie \
    erst nach erfolgreicher Registrierung aus und beendet den Block bei fehlgeschlagener Anlage. Nutze \
    worktree: false bis Git eingerichtet ist, einen vollständigen Vertrag und ein eigenes Goal der neuen \
    Session. Behaupte keine Projekt-/Session-ID und keinen gestarteten Worker vor deren Quittung.
    """

    static let planFirstRule = """
    plan_zuerst: true startet die neue Session im nativen Plan-Modus ihres Anbieters: Sie legt zuerst \
    einen Plan vor und ändert erst nach dessen Freigabe etwas. Nur für große oder riskante Aufträge \
    (mehrere Module, Architektur, Migration, unklarer Umfang); sonst false.
    """
}
