import CodexAPI
import Foundation

/// Presentation of measured scope; a count inside a native page is never a full-history count.
enum RuntimeSwitchPreviewText {
    static func mode(_ mode: RuntimeSwitchPreviewMode) -> String {
        switch mode {
        case .independentCopy: String(localized: "Unabhängige neue Session · Quelle bleibt geöffnet", bundle: .main)
        case .boundedHandoff: String(localized: "Wechsel mit Kontextübernahme", bundle: .main)
        case .nativeHistory: String(localized: "Wechsel mit vollständigem nativem Verlauf", bundle: .main)
        }
    }

    static func goalState(_ state: CodexThreadGoalState) -> String {
        switch state {
        case .active: String(localized: "Aktiv", bundle: .main)
        case .paused: String(localized: "Pausiert", bundle: .main)
        case .blocked: String(localized: "Blockiert", bundle: .main)
        case .usageLimited: String(localized: "Kontingent erreicht", bundle: .main)
        case .budgetLimited: String(localized: "Zielbudget erreicht", bundle: .main)
        case .complete: String(localized: "Abgeschlossen", bundle: .main)
        }
    }

    static func coverage(_ preview: RuntimeSwitchPreview) -> [String] {
        let context = preview.context
        var lines: [String] = []
        lines.append(String(
            localized: "Enthalten: \(context.visibleHistory.count) sichtbare Nachrichten.", bundle: .main,
        ))
        if preview.mode == .nativeHistory {
            lines.append(String(
                localized: "Der Auszug dient der Vorschau; der native Verlauf bleibt vollständig erhalten.",
                bundle: .main,
            ))
            if preview.nativeGoal != nil, preview.sourceBinding.accountID != preview.target.accountID {
                lines.append(String(
                    localized: """
                    Das native Ziel bleibt mit seiner ID, seinem Budget und bisherigen Verbrauch erhalten.
                    """,
                    bundle: .main,
                ))
            }
        }
        lines.append(String(
            localized: "Werkzeugausgaben und interne Ereignisse sind im Nachrichtenausschnitt nicht enthalten.",
            bundle: .main,
        ))
        lines += measurements(context)
        if let archive = preview.archive {
            lines.append(String(
                localized: """
                Privates Vollarchiv: \(archive.messageCount) sichtbare Nachrichten, \
                über Quellenverweise zugänglich.
                """,
                bundle: .main,
            ))
        }
        return lines
    }

    private static func measurements(_ context: CodexHandoffContext) -> [String] {
        var lines: [String] = []
        if let coverage = context.coverage {
            if let turns = coverage.observedTurnCount {
                lines.append(String(localized: "Gelesen: die jüngsten \(turns) Turns.", bundle: .main))
            }
            if coverage.hasEarlierTurns {
                lines.append(String(
                    localized: "Weitere ältere Turns wurden nicht gelesen; ihre Nachrichtenanzahl ist unbekannt.",
                    bundle: .main,
                ))
            }
            lines.append(String(
                localized: "Im gelesenen Bereich ausgelassen: \(context.omittedMessageCount) Nachrichten.",
                bundle: .main,
            ))
            lines.append(String(
                localized: "Gekürzte Nachrichtentexte: \(coverage.truncatedMessageCount).",
                bundle: .main,
            ))
            if coverage.goalWasTruncated {
                lines.append(String(
                    localized: "Der aus dem Verlauf gelesene Zieltext wurde gekürzt.",
                    bundle: .main,
                ))
            }
            if coverage.planWasTruncated {
                lines.append(String(
                    localized: "Der letzte Plan wurde gekürzt.",
                    bundle: .main,
                ))
            }
        } else {
            lines.append(String(localized: "Die vollständige Verlaufsabdeckung ist nicht belegt.", bundle: .main))
        }
        return lines
    }
}
