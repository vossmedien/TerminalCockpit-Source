import AutomationDomain
import SwiftUI

struct ScheduleMailModeFields: View {
    @Binding var selection: ScheduledMailSelection?
    let reference: MailMessageReference
    let query: MailQuery

    var body: some View {
        Picker(String(localized: "Mail zum Termin", bundle: .main), selection: Binding(
            get: {
                if case .latest = selection {
                    1
                } else {
                    0
                }
            },
            set: { mode in
                selection = mode == 0 ? .message(reference) : .latest(sourceID: reference.sourceID, query: query)
            },
        )) {
            Text("Diese ausgewählte Nachricht", bundle: .main).tag(0)
            Text("Neueste Nachricht dieser Suche", bundle: .main).tag(1)
        }
        Text(
            "Bei einer Suche wird die zum Ausführungszeitpunkt neueste passende Nachricht einmal festgehalten.",
            bundle: .main,
        )
        .font(.caption).foregroundStyle(.secondary)
    }
}
