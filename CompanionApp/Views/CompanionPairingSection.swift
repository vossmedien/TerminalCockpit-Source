import SwiftUI

struct CompanionPairingSection: View {
    @Environment(CompanionEnvironment.self) private var environment
    @State private var presentation: CompanionPairingPresentation?
    @State private var showsPairing = false
    @State private var error: String?

    var body: some View {
        Section {
            if environment.confirmedPairID != nil {
                Label("Kopplung bestätigt", systemImage: "checkmark.shield")
                    .foregroundStyle(Theme.doneText)
            }
            Button("Mit Mac koppeln", systemImage: "link") {
                do {
                    presentation = try environment.makePairingPresentation()
                    showsPairing = true
                    error = nil
                } catch {
                    self.error = String(localized: "Die sichere Kopplung ist derzeit nicht verfügbar.")
                }
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(Theme.paper)
            }
        } header: {
            Text("Sichere Verbindung")
        } footer: {
            Text(
                """
                Öffne die iPhone-Kopplung in den Mac-Einstellungen. \
                Vergleiche den Code und bestätige auf beiden Geräten. Die Freigabe legt der Mac fest.
                """,
            )
        }
        .sheet(isPresented: $showsPairing, onDismiss: { presentation = nil }, content: {
            if let presentation {
                CompanionPairingFlowView(presentation: presentation)
            }
        })
    }
}
