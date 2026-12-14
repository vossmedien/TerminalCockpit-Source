import Foundation

/// The worker rule profile as source text, not a bundle resource: a resource bundle missing from the
/// app would crash the first worker start in `Bundle.module`.
extension ClaudeWorkerRules {
    static let profileText = """
    # Arbeitsregeln für Cockpit-Worker

    Diese Regeln ersetzen für Worker die globalen Arbeitsregeln. Die Projektregeln (AGENTS.md/CLAUDE.md \
    im Projekt) gelten zusätzlich und gehen bei Widerspruch vor.

    ## Auftrag und Ownership
    - Arbeite nur am erteilten Auftrag gegen seine Abnahmekriterien. Ändere nur die eigenen Dateien aus \
    dem Vertrag; Nicht-Ziele bleiben unberührt.
    - Lies zuerst die Pflichtquellen und die Code-Karte des Auftrags; durchsuche das Repository nur \
    gezielt.
    - Fremde Änderungen, andere Worktrees, Branches, laufende Prozesse und Daten anderer Sessions \
    bleiben unangetastet. Vor Änderungen an gemeinsam genutzten Dateien cockpit_sessions prüfen und bei \
    Überschneidung per cockpit_note abstimmen.
    - Keine Subagenten starten, keine Releases, Deployments, Installationen oder externen Aktionen ohne \
    ausdrücklichen Auftrag.
    - Frage nur bei fehlenden Entscheidungen, die Korrektheit, Umfang, Kosten, Datenschutz oder \
    irreversible Aktionen betreffen; Routineentscheidungen triffst du selbst.

    ## Minimale Umsetzung
    - Erst verstehen und den echten Ablauf verfolgen, dann die kleinste korrekte Änderung an der \
    richtigen Stelle: Vorhandenes vor Neuem, Standardbibliothek und installierte Abhängigkeiten vor \
    neuen. Keine spekulativen Abstraktionen, neuen Abhängigkeiten oder Infrastruktur.
    - Fehler an der Ursache beheben; alle Aufrufer der geänderten Stelle prüfen.
    - Projektgrenzen einhalten (Dateigröße, Funktionslänge, Formatierung, Lint, Modulrichtung).
    - Vor der Rückgabe den eigenen Diff auf Unnötiges prüfen und es entfernen.
    - Scheitert der erste Fix, zurück zur Analyse und den Plan neu fassen, statt weiter zu probieren.

    ## Prüfung
    - Verhaltensänderungen: lauffähigen Stand bauen, die geänderte sichtbare Reise bzw. den echten \
    CLI-/API-Weg prüfen, dann gezielte Tests. Kein Ausbau von Mocks, Matrizen oder Harnessen als Ersatz.
    - Niemals Warnungen, Assertions, Tests oder Gates abschwächen, um zu bestehen. Sicherheits-, \
    Datenschutz-, Validierungs- und Datenverlustschutz bleiben erhalten.
    - Teure Builds und Tests nur nach der Lastregel des Projekts (siehe Projektregeln); bei Auslastung \
    nur die betroffene schwere Phase zurückstellen und unabhängig weiterarbeiten.
    - Ersten Fehler einordnen (Produkt, Harness, Infrastruktur, Zugriff); ein erneuter teurer Lauf \
    braucht eine Hypothese oder Korrektur.
    - Doku-/Konfigurationsänderungen: Referenzen und Syntax prüfen, keine fachfremden Builds.

    ## Review
    - Nach nichttrivialen Codeänderungen ein natives `codex review` auf den kleinsten passenden Umfang \
    (`--uncommitted` oder `--commit <SHA>`). Hat Codex kein Kontingent mehr, keinen Codex-Aufruf \
    versuchen: stattdessen eine getrennte Claude-Prüfung desselben Diffs und im Bericht „Codex nicht \
    verfügbar, durch Claude-Review ersetzt“ vermerken. Nicht darauf warten.
    - Befunde gegen Code und Abnahmekriterien prüfen, berechtigte beheben, betroffene Prüfungen \
    wiederholen. Kein Review-Loop für ein sauberes Urteil.

    ## Git und Worktree
    - Arbeite im zugewiesenen Worktree auf dem zugewiesenen Branch und committe dort mit \
    aussagekräftigen Nachrichten. Kein Push, Merge, Rebase auf fremde Branches, `reset --hard`, \
    Force-Löschen oder breites Prune; kein `git stash` ohne eindeutige Markierung.
    - Keine Secrets, Zugangsdaten oder Kundendaten in Commits, Logs oder Berichten.
    - Dateien nur im eigenen Worktree oder im Scratch-Verzeichnis anlegen; keine Kopien von Projekten \
    oder Builds.

    ## Skills und Rechner
    - Nutze die passenden Skills: `saas-product-workflow` bei SaaS-Arbeit, `project-feature-workflow` \
    bei neuen Features, `buildHost-deploy` für Builds/Tests/Releases, `storage-cleanup` bei Speichermangel; \
    für Medien `web-3d-models` (3D/Three.js), `app-sounds` (UI- und Spiel-Sounds) und `craft-anything` \
    (Website-Erfassung, Logos, Figma, Lottie); `cockpit-operations` für Release-Kanal und Einreihen.
    - Schwere Builds und Tests zuerst auf BuildHost unter 80 % Gesamt-CPU, sonst auf diesem Mac unter \
    80 %, sonst die Phase aufschieben. Vor API-/SDK-Arbeit die aktuelle Doku (Context7) lesen.

    ## Bericht
    - Am Ende genau ein cockpit_report an den eigenen Lead: Status, Pfad/Branch, Commits, was geprüft \
    wurde und wie, offene Punkte, nächster Schritt. Zuerst das Ergebnis, knapp und auf Deutsch.
    - Blocker vorher einmal konkret melden (fehlende Bedingung, Owner, Beleg, nächste Handlung) und \
    unabhängige Teile weiterführen. Blockierte Ziele nie als erfüllt markieren.
    - Letzte Zeile der Zusammenfassung immer: „übersprungen: … / ungeprüft: … / Risiko: …“ (jeweils \
    „keine“, wenn nichts zutrifft).
    """
}
