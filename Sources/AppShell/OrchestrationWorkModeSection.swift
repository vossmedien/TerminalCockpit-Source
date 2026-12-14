import CoreDomain
import SwiftUI

/// How much the coordinator does on its own: the mode, explained honestly, and what it may
/// deliver without asking.
struct OrchestrationWorkModeSection: View {
    @Binding var draft: OrchestrationSettings

    var body: some View {
        Section(String(localized: "Arbeitsweise", bundle: .main)) {
            Picker(String(localized: "Modus", bundle: .main), selection: $draft.mode) {
                ForEach(OrchestrationMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Text(explanation).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if draft.mode == .suggest {
                Toggle(String(localized: "Rückfragen selbst beantworten", bundle: .main), isOn: Binding(
                    get: { draft.answersQuestionsAutomatically }, set: { draft.autoAnswer = $0 },
                ))
                Toggle(
                    String(localized: "Abschluss anstoßen, wenn das Ziel erreicht ist", bundle: .main),
                    isOn: Binding(
                        get: { draft.deliversCompletionAutomatically }, set: { draft.autoCompletion = $0 },
                    ),
                )
                Toggle(String(localized: "Arbeitspakete an Subagenten delegieren", bundle: .main), isOn: Binding(
                    get: { draft.delegatesAutomatically }, set: { draft.autoDelegation = $0 },
                ))
            }
            Toggle(String(localized: "YOLO: Ja/Nein-Fragen automatisch bestätigen", bundle: .main), isOn: Binding(
                get: { draft.confirmsYesNoAutomatically }, set: { draft.yolo = $0 },
            ))
            .help(String(
                localized: "Klare Ja/Nein-Fragen und Worker-Freigaben mit Ja beantworten; im Verlauf vermerkt.",
                bundle: .main,
            ))
            if draft.confirmsYesNoAutomatically {
                Toggle(
                    String(localized: "Schutzliste: Geld, Käufe und Zugangsdaten trotzdem fragen", bundle: .main),
                    isOn: Binding(get: { draft.yoloKeepsSensitiveQuestions }, set: { draft.yoloGuard = $0 }),
                )
                .padding(.leading, 18)
            }
            if draft.mode != .observe {
                Stepper(value: Binding(
                    get: { draft.automaticWorkMinimum }, set: { draft.automaticWorkMinimumRemainingPercent = $0 },
                ), in: 0 ... 100) {
                    Text(String(
                        localized: "Mindestkontingent für automatische Arbeit: \(draft.automaticWorkMinimum) %",
                        bundle: .main,
                    ))
                }
                Text(String(
                    localized: "0 % = ohne Rücksicht auf Kontingent, auch für anspruchsvolle Aufträge.",
                    bundle: .main,
                ))
                .font(.caption).foregroundStyle(.secondary)
            }
            Stepper(value: Binding(
                get: { Int(draft.workerCloseDelay / 60) }, set: { draft.finishedWorkerCloseMinutes = $0 },
            ), in: 0 ... 1440) {
                Text(String(
                    localized: "Fertige Worker schließen nach: \(Int(draft.workerCloseDelay / 60)) Min.",
                    bundle: .main,
                ))
            }
            Text(String(
                localized: "Kontoreserven gelten zusätzlich. Automatisches Schließen erhält den Worktree.",
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var explanation: String {
        switch draft.mode {
        case .observe:
            String(localized: "Bewertet nur und schickt den Sessions nichts.", bundle: .main)
        case .suggest:
            String(
                localized: """
                Folgeaufträge schlägt er dir vor. Die unten aktivierten Dinge erledigt er selbst; \
                echte Entscheidungen (Geld, Konten, Freigaben) landen immer bei dir.
                """,
                bundle: .main,
            )
        case .steer:
            String(
                localized: """
                Stellt alle Folgeaufträge selbst zu. Echte Entscheidungen (Geld, Konten, Freigaben) \
                landen weiterhin bei dir.
                """,
                bundle: .main,
            )
        }
    }
}
