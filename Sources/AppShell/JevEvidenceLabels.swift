import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import ReleaseChannelFeature
import SwiftUI

/// Presents recorded metadata only; it cannot route, settle, log or execute a decision.
struct JevRecordEvidence: View {
    let projection: JevRecordEvidenceProjection

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Belege").font(.headline).foregroundStyle(CockpitSignal.paper)
            outcome
            Divider()
            effects
            if let recommendation = projection.delegation {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text("Damals empfohlen").font(.callout.weight(.semibold))
                    Text(JevEvidenceLabels.model(recommendation.modelRequirement))
                    Text(JevEvidenceLabels.context(recommendation.contextDependency))
                    Text("Keine Bestätigung von Start, verwendetem Modell oder Ergebnis.")
                        .font(.caption).foregroundStyle(CockpitSignal.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.callout)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CockpitSignal.surfaceRaised, in: RoundedRectangle(
            cornerRadius: CockpitSignal.rowRadius, style: .continuous,
        ))
        .accessibilityIdentifier("jev.detail.evidence")
    }

    private var outcome: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Ergebnisquelle").font(.callout.weight(.semibold))
            if projection.hasOutcome {
                Text(JevEvidenceLabels.outcome(projection.outcomeSource))
                Text(JevEvidenceLabels.outcomeNote(projection.outcomeSource))
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            } else {
                Text("Noch kein Vergleichsergebnis erfasst.").foregroundStyle(CockpitSignal.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var effects: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Ausführungsbelege").font(.callout.weight(.semibold))
            if projection.effects.isEmpty {
                Text("Keine Ausführungsbelege erfasst.").foregroundStyle(CockpitSignal.secondary)
            } else {
                ForEach(projection.effects) { effect in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(JevEvidenceLabels.kind(effect.kind)).fontWeight(.medium)
                        Text(verbatim: JevEvidenceLabels.status(effect.status) + " · "
                            + JevEvidenceLabels.reason(effect.reason))
                        Text(effect.at.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption2).foregroundStyle(CockpitSignal.secondary)
                        if let note = JevEvidenceLabels.effectNote(effect) {
                            Text(note).font(.caption).foregroundStyle(CockpitSignal.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            Text("Modus und Konfidenz belegen keine Ausführung.")
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
        }
    }
}

enum JevEvidenceLabels {
    static func outcome(_ source: DecisionOutcomeSource?) -> String {
        switch source {
        case .coordinatorProxy: String(localized: "Koordinator-Vergleich", bundle: .main)
        case .userReplyShape: String(localized: "Antwortform abgeleitet", bundle: .main)
        case .actualResponder: String(localized: "Antwortgeber beobachtet", bundle: .main)
        case .turnContinuationHeuristic: String(localized: "Folgeturn abgeleitet", bundle: .main)
        case .nativeObservation: String(localized: "Nativ beobachtet", bundle: .main)
        case .humanReview: String(localized: "Menschliche Prüfung", bundle: .main)
        case .externalDelegationReport: String(localized: "Ergebnis des externen Workers", bundle: .main)
        case nil: String(localized: "Herkunft nicht erfasst", bundle: .main)
        }
    }

    static func outcomeNote(_ source: DecisionOutcomeSource?) -> String {
        switch source {
        case .coordinatorProxy:
            String(
                localized: "Vergleich mit der Koordinatoraktion; keine unabhängige Qualitätsbewertung.",
                bundle: .main,
            )
        case .userReplyShape:
            String(
                localized: "Aus der späteren Antwortform abgeleitet; kein Nachweis der richtigen Rückfrage.",
                bundle: .main,
            )
        case .actualResponder:
            String(
                localized: "Der tatsächliche Antwortgeber ist beobachtet; die Antwortqualität bleibt offen.",
                bundle: .main,
            )
        case .turnContinuationHeuristic:
            String(localized: "Aus einem späteren Turn abgeleitet; der Goalabschluss bleibt separat.", bundle: .main)
        case .nativeObservation:
            String(localized: "Beobachtung des nativen Ablaufs; keine unabhängige Qualitätsbewertung.", bundle: .main)
        case .humanReview:
            String(localized: "Als menschliche Prüfung protokolliertes Vergleichsergebnis.", bundle: .main)
        case .externalDelegationReport:
            String(localized: "Gemeldetes Worker-Ergebnis; kein Vergleich für das Zustandsurteil.", bundle: .main)
        case nil:
            String(localized: "Die Ergebnisquelle fehlt; die Qualität ist nicht belegt.", bundle: .main)
        }
    }

    static func kind(_ kind: DecisionEffect.Kind) -> String {
        switch kind {
        case .sessionAssessmentSkipped: String(localized: "Auslassen einer Sessionbewertung", bundle: .main)
        case .coordinatorRoundSkipped: String(localized: "Auslassen einer Koordinatorrunde", bundle: .main)
        case .questionPresented: String(localized: "Frageanzeige", bundle: .main)
        case .terminalInputSubmitted: String(localized: "Eingabeübermittlung", bundle: .main)
        case .delegationStarted: String(localized: "Nativer Unteragentstart", bundle: .main)
        case .externalWorkerModel: String(localized: "Modell eines externen Workers", bundle: .main)
        }
    }

    static func status(_ status: DecisionEffect.Status) -> String {
        switch status {
        case .applied: String(localized: "Bestätigt", bundle: .main)
        case .prevented: String(localized: "Verhindert", bundle: .main)
        case .fallback: String(localized: "Regelpfad", bundle: .main)
        case .failed: String(localized: "Fehlgeschlagen", bundle: .main)
        case .unknown: String(localized: "Unklar", bundle: .main)
        }
    }

    static func reason(_ reason: DecisionEffect.Reason?) -> String {
        switch reason {
        case .confidencePassed: String(localized: "Schwelle erreicht", bundle: .main)
        case .belowThreshold: String(localized: "Unterhalb der Schwelle", bundle: .main)
        case .shadowMode: String(localized: "Nur beobachtet", bundle: .main)
        case .disabled: String(localized: "Jev deaktiviert", bundle: .main)
        case .emergencyStop: String(localized: "Notaus aktiv", bundle: .main)
        case .staleSituation: String(localized: "Situation inzwischen geändert", bundle: .main)
        case .authorizationDenied: String(localized: "Keine Aktionsfreigabe", bundle: .main)
        case .requesterChoice, .notApplicable: workerModelReason(reason)
        case .nativeAccepted, .nativeRejected, .transportFailure, .missingEvidence: nativeReason(reason)
        case nil: String(localized: "Widersprüchliche Belege", bundle: .main)
        }
    }

    private static func workerModelReason(_ reason: DecisionEffect.Reason?) -> String {
        reason == .requesterChoice ? String(localized: "Vorgabe des Auftraggebers", bundle: .main)
            : String(localized: "Keine Änderung angezeigt", bundle: .main)
    }

    private static func nativeReason(_ reason: DecisionEffect.Reason?) -> String {
        switch reason {
        case .nativeAccepted: String(localized: "Nativ angenommen", bundle: .main)
        case .nativeRejected: String(localized: "Nativ abgewiesen", bundle: .main)
        case .transportFailure: String(localized: "Übermittlung fehlgeschlagen", bundle: .main)
        default: String(localized: "Ausführung nicht belegt", bundle: .main)
        }
    }

    static func effectNote(_ effect: JevRecordEvidenceProjection.Effect) -> String? {
        guard effect.status == .applied else { return nil }
        switch effect.kind {
        case .terminalInputSubmitted:
            return String(localized: "Bestätigt die Übermittlung; der Ausführungserfolg bleibt offen.", bundle: .main)
        case .delegationStarted:
            return String(
                localized: "Bestätigt den nativen Start; verwendetes Modell und Ergebnis bleiben separat.",
                bundle: .main,
            )
        case .externalWorkerModel:
            return String(
                localized: "Bestätigt das gewählte Modell; das Worker-Ergebnis bleibt separat.",
                bundle: .main,
            )
        case .sessionAssessmentSkipped, .coordinatorRoundSkipped:
            return String(localized: "Kein Nachweis gemessener Token- oder Zeitersparnis.", bundle: .main)
        case .questionPresented:
            return nil
        }
    }

    static func model(_ requirement: DecisionDelegationRecommendation.ModelRequirement) -> String {
        switch requirement {
        case .mechanical: String(localized: "Mechanischer Bedarf", bundle: .main)
        case .routine: String(localized: "Routinebedarf", bundle: .main)
        case .demanding: String(localized: "Hoher Modellbedarf", bundle: .main)
        case .unknown: String(localized: "Modellbedarf unklar", bundle: .main)
        }
    }

    static func context(_ dependency: DecisionDelegationRecommendation.ContextDependency) -> String {
        switch dependency {
        case .independent: String(localized: "Eigenständige Teilaufgabe", bundle: .main)
        case .parentContext: String(localized: "Hauptkontext erforderlich", bundle: .main)
        case .unknown: String(localized: "Kontextbedarf unklar", bundle: .main)
        }
    }
}
