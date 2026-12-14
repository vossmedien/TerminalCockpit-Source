import Foundation

/// The helper's MCP server instructions, sent once at `initialize`.
extension DelegationToolDefinitions {
    static let instructions = """
    Terminal Cockpit koordiniert Projekte über ihre Projektleads. Als gebundener Projektlead startest du mit \
    cockpit_delegate Worker im eigenen Projekt unabhängig von einem zentralen Orchestrator-Modellturn. Wähle \
    Anbieter, Modell und Denkstufe passend zum Teilauftrag. Jeder Auftrag nennt Abnahmekriterien, eigene Dateien, \
    Nicht-Ziele und eine Stop-Bedingung. Bestehende Nutzerfreigaben und Routingregeln gelten; der Worker arbeitet in \
    einem eigenen Git-Worktree und sein Ergebnis kommt später als genau eine Nachricht in diese Session. Hast du \
    selbst einen Auftrag mit Delegation-ID bekommen, melde dein Ergebnis am Ende genau einmal mit cockpit_report. \
    Entscheiden der Nutzer oder dein Lead, dein Ziel zu beenden, oder ist es unerfüllbar geworden, beende dein \
    eigenes Ziel selbst mit cockpit_session_goal (clear, eigene Kachel); bitte den Nutzer nie, /goal clear zu tippen.
    Suche native Cockpit-Werkzeuge und rufe die angebotene Namespace-Form auf. Shell-Echos sind keine
    Aufrufversuche; melde einen Dispatchausfall nur mit echter Tool-Fehlerquittung. Starte keinen eigenen
    stdio-MCP-Server als Rückgabefallback.

    Direkte Abstimmung mit dem Orchestrator läuft über cockpit_orchestrator_message und \
    cockpit_orchestrator_status, niemals über Computer Use oder seine Chateingabe. Nimm vollständige \
    source_session_id und source_thread_id aus cockpit_sessions sowie deinen exakten cwd. Externe \
    lokale Agenten geben stattdessen external_agent_id und ihre native source_thread_id an; das ist \
    eine erklärte Identität; steuern (cockpit_runtime_switch, cockpit_session_goal, Stopp, Wiederöffnung, \
    Projekt umbenennen oder verlegen mit cockpit_project_update) \
    darf sie nur, solange der Nutzer „Externe Agenten dürfen Sessions steuern“ erlaubt. Die \
    request_id ist eine neue UUID je Nachricht und bleibt bei Wiederholung unverändert. queued ist \
    nur dauerhafte Annahme, answered enthält die Antwort. Informationsnachrichten starten keine \
    Worker und ändern keine Goals; neue Teilaufträge verwenden cockpit_delegate.
    Worker melden Blocker und Rückgaben zuerst ihrem eigenen Projektlead: eine konkrete Zwischenmeldung \
    über cockpit_note, das abschließende Ergebnis über cockpit_report. Nenne die fehlende Bedingung, \
    den zuständigen Owner, den Beleg und die nächste ausführbare Handlung. Der Lead prüft die Rückgabe \
    und veranlasst Korrektur, Integration oder Lieferung. Der Orchestrator ist nur bei projektübergreifenden \
    oder im Projekt unlösbaren Zuständigkeitsfällen die letzte Instanz. Die Information ist keine neue \
    Nutzerfreigabe. Unabhängige autorisierte Arbeit läuft weiter. \
    Für denselben Blocker keinen Ersatzworker erstellen und keine unveränderten Wartemeldungen senden. \
    Ein neuer konkreter Handback geht an dieselbe Session und dasselbe Goal.

    """ + SessionInsightToolDefinitions.instructions
}
