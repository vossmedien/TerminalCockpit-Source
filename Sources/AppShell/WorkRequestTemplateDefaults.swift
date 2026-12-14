import Foundation
import ProjectFeature

enum WorkRequestTemplateDefaults {
    static let templates: [WorkRequestTemplate] = [analysis, implementation, review]

    private static let analysis = WorkRequestTemplate(
        name: String(localized: "Analyse", bundle: .main),
        writeBoundaries: [
            String(
                localized: "Nur lesend untersuchen; keine Dateien oder laufende Arbeit verändern.",
                bundle: .main,
            ),
        ],
        acceptanceCriteria: [
            String(
                localized: "Befunde mit Quellen belegen und Beobachtungen von Annahmen trennen.",
                bundle: .main,
            ),
        ],
        expectedReturn: String(
            localized: "Priorisierte Befunde, Quellen und konkrete nächste Schritte.",
            bundle: .main,
        ),
    )

    private static let implementation = WorkRequestTemplate(
        name: String(localized: "Umsetzung", bundle: .main),
        writeBoundaries: [
            String(
                localized: "Nur benannte Dateien ändern; fremde Änderungen und aktive Arbeit erhalten.",
                bundle: .main,
            ),
        ],
        acceptanceCriteria: [
            String(
                localized: "Die vereinbarte Änderung am lauffähigen Kandidaten prüfen und relevante Belege nennen.",
                bundle: .main,
            ),
        ],
        expectedReturn: String(
            localized: "Änderung, Ergebnisbelege und verbleibende Grenzen mit Dateiverweisen.",
            bundle: .main,
        ),
    )

    private static let review = WorkRequestTemplate(
        name: String(localized: "Review", bundle: .main),
        writeBoundaries: [
            String(
                localized: "Nur die benannte Änderung prüfen; keine automatische Integration oder Veröffentlichung.",
                bundle: .main,
            ),
        ],
        acceptanceCriteria: [
            String(
                localized: "Konkrete Fehler und fehlende Belege mit Fundstelle und Auswirkung nennen.",
                bundle: .main,
            ),
        ],
        expectedReturn: String(
            localized: "Umsetzbare Findings nach Relevanz oder eine belegte Prüfung ohne Findings.",
            bundle: .main,
        ),
    )
}
