import AutomationDomain
import CoreDomain
import SwiftUI

struct ScheduleExecutionFields: View {
    @Binding var choice: ScheduledExecutionChoice
    let accounts: [ScheduledAccountOption]

    var body: some View {
        Section(String(localized: "Ausführung", bundle: .main)) {
            Picker(String(localized: "Account", bundle: .main), selection: $choice.accountID) {
                Text("Am Ziel / automatisch", bundle: .main).tag(AccountID?.none)
                ForEach(accounts) { Text($0.title).tag(Optional($0.id)) }
            }
            TextField(String(localized: "Anbieter (optional)", bundle: .main), text: field(\.provider))
            TextField(String(localized: "Modell (optional)", bundle: .main), text: field(\.model))
            TextField(String(localized: "Denkstufe (optional)", bundle: .main), text: field(\.reasoningEffort))
            Text(
                """
                Leere Felder folgen dem Ziel und den verfügbaren Einstellungen. Änderungen am Ziel werden vor \
                der Ausführung geprüft.
                """,
                bundle: .main,
            )
            .font(.caption).foregroundStyle(.secondary)
        }
        .onChange(of: choice.accountID) { _, id in
            choice.provider = accounts.first { $0.id == id }?.provider
        }
    }

    private func field(_ path: WritableKeyPath<ScheduledExecutionChoice, String?>) -> Binding<String> {
        Binding(get: { choice[keyPath: path] ?? "" }, set: {
            let value = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            choice[keyPath: path] = value.isEmpty ? nil : value
        })
    }
}
