import DesignSystem
import SessionFeature
import SwiftUI

/// "Feste Anweisung für alle Sitzungen": by default every session answers in German, whatever language
/// a task, a message of the Cockpit or a tool result is in. Each provider's adapter carries it.
struct StandingInstructionSettings: View {
    @AppStorage(SessionStandingInstruction.key) private var text = SessionStandingInstruction.defaultText

    var body: some View {
        Section(String(localized: "Feste Anweisung für alle Sitzungen", bundle: .main)) {
            TextEditor(text: $text)
                .frame(minHeight: 90)
                .cockpitSignalTextField()
                .accessibilityLabel(String(localized: "Feste Anweisung für alle Sitzungen", bundle: .main))
                .onChange(of: text) { _, new in
                    // Every launch carries it in one argument; a pasted text beyond this is cut here, visibly.
                    let limit = SessionStandingInstruction.maximumLength
                    if new.unicodeScalars.count > limit {
                        text = String(String.UnicodeScalarView(new.unicodeScalars.prefix(limit)))
                    }
                }
            Text(String(
                localized: """
                Gilt für jede Sitzung jedes Anbieters, für Chats, Worker, den Orchestrator und das Sprachgespräch \
                am Mac, ab dem nächsten Start oder Fortsetzen einer Sitzung. Ein Codex-Verlauf, der schon vorher \
                lief, und seine Abzweigungen übernehmen eine neue Anweisung erst in einer neuen Sitzung; das \
                Sprachgespräch auf dem iPhone antwortet unabhängig davon auf Deutsch. Höchstens \
                \(SessionStandingInstruction.maximumLength) Zeichen, leer: keine feste Anweisung.
                """,
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(.secondary)
            Button(String(localized: "Standardtext", bundle: .main)) {
                UserDefaults.cockpit.removeObject(forKey: SessionStandingInstruction.key)
            }
            .disabled(text == SessionStandingInstruction.defaultText)
        }
    }
}
