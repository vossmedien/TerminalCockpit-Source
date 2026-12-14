# Contributing to Terminal Cockpit

## Arbeitsgrenze

Mit der aktuellen Aufgabe in `docs/EXECUTION_STATE.md` beginnen (kurzer Ist-Stand: Einträge ersetzen statt anhängen, höchstens 12 KB). `docs/history/` nur bei konkreter Frage gezielt durchsuchen. Bei Meilensteinarbeit den betroffenen Roadmap-/Abnahmeabschnitt und seine offenen Befunde lesen; für Wartungsfixes genügt der betroffene Vertrag. Backlog, letztes Audit und ADRs nur laden, soweit sie die anstehende Entscheidung betreffen. Wartung braucht keinen künstlich neuen Meilenstein. Bestehende Benutzeränderungen und fremde Kandidaten werden nicht überschrieben.

Wo eine Änderung liegt, steht in [ROUTING.md](ROUTING.md): eine Zeile je Änderungsklasse mit *Gehe zu*, *Lade* und *Überspringe*, dazu eine `CONTEXT.md` je Bereich. Die Karten beschreiben Besitz, Grenzen und verweisen auf die Stelle, an der eine Regel geschrieben steht; die Regeln selbst bleiben in dieser Datei, in den ADRs und in `Scripts/`. Ändert eine Arbeit den Vertrag eines Bereichs, wird seine Karte im selben Commit aktualisiert (`Scripts/check-context-maps.sh`).

## Architektur

- Domain- und API-Module importieren keine Features oder Adapter.
- Features besitzen ihre Systemports und hängen nicht von konkreten SQLite-, JSON-RPC-,
  Prozess-, AppKit- oder SwiftTerm-Adaptern ab.
- Adapter dürfen das Feature importieren, dessen Port sie implementieren; die umgekehrte Kante ist
  verboten. `AccountRuntimeAdapter` ist die ausdrücklich benannte Composition-Bridge zwischen den
  Account-, Model-, Session- und Usage-Ports.
- `AppShell` und das App-Target sind Composition Roots und injizieren konkrete Adapter explizit.
- UI enthält keine Prozess-, Persistenz- oder Protokolllogik.
- Neue Systemgrenzen oder dauerhafte Abweichungen benötigen ein ADR.

## Prüfung während Entwicklung und Abnahme

Bei Verhaltensänderungen zuerst einen lauffähigen Kandidaten bauen/installieren und die betroffene sichtbare Reise prüfen, danach passende bestehende Qualitäts-/Regressionstests. Für reine Dokumentation Referenzen und Regelkonsistenz prüfen; keine Anwendungsbuilds starten.

Die folgenden bestehenden Gates gehören zur betroffenen Meilenstein-/Releaseabnahme; normale Wartung wählt daraus die relevanten Prüfungen. Bootstrap nur bei fehlenden oder geänderten Werkzeugvoraussetzungen ausführen. Generierungs-, Modul-/Größen-, Warnungs- und Releaseverträge bleiben in ihrem betroffenen Umfang verbindlich:

```bash
Scripts/bootstrap-tools.sh
Scripts/generate-project.sh --check
Scripts/quality.sh --skip-bootstrap
swift test --parallel
swift build -c release
xcodebuild -project TerminalCockpit.xcodeproj -scheme TerminalCockpit -configuration Debug CODE_SIGNING_ALLOWED=NO build
```

Produktionsdateien dürfen höchstens 350 nichtleere Zeilen enthalten (Nutzerentscheidung 17.10.2026, vorher 250); das Gate schlägt oberhalb
dieser Grenze fehl. SwiftUI-Dateien erhalten ab 181 Zeilen zusätzlich einen Reviewhinweis.
Funktionen zielen auf höchstens 40 Zeilen. Neue Warnungen, flaky Tests, Secrets oder unredigierte
Runtime-Evidenz sind nicht zulässig.

### Qualitätsgate

Risikoklasse, Pflichtstufen und Nachweisarten stehen in [docs/QUALITY_GATE.md](docs/QUALITY_GATE.md)
und [ADR 0048](docs/adr/0048-quality-gate-and-risk-classes.md). Ein Auftrag wird erst abgenommen,
wenn die Kriterien **und** die Pflichtstufen der aktuellen Vertragsrevision belegt sind. Eine
benannte Abnahme ersetzt keine Pflichtstufe; ein Review in `productive` muss unabhängig belegt
sein. Neue Workflow-Dokumente nennen `risk`, `securityRelevant` und `visibleChange`;
Bestandsdokumente ohne diese Felder bleiben lesbar und zeigen „Risikoklasse fehlt".

## Audit

Beim Abschluss eines Meilensteins wird `docs/audits/<milestone>.md` mit Akzeptanzmatrix, Build-/Testkommandos, Runtime-Evidenz, Performance-, Security- und Accessibilityprüfung sowie dem exakten nächsten Startpunkt erstellt beziehungsweise aktualisiert. Erst ein `PASS` oder zulässiges `PASS WITH ADR` öffnet den nächsten Meilenstein.

Wartungsfixes halten Änderung, exakten Kandidaten, betroffene Reise und wesentliche Grenzen im bestehenden Checkpoint/Befund fest. Sie wiederholen keine abgeschlossenen fachfremden Meilensteinaudits. Neue Evidenz, die eine frühere Abnahme widerlegt, öffnet den betroffenen Befund erneut; fehlende Hardware-, Signatur- oder externe Nachweise bleiben ausdrücklich offen.
