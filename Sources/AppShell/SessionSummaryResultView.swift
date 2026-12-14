import CompanionAPI
import DesignSystem
import SwiftUI

struct SessionSummaryResultView: View {
    let result: CompanionSessionSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Zusammenfassung", systemImage: "text.alignleft").font(.cockpitSignal(.headline))
                Spacer()
                Text(result.model).font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
            switch result.status {
            case .running:
                ProgressView("Verlauf erfassen und Zusammenfassung erstellen …").padding(.vertical, 16)
            case .failed:
                Label(result.error ?? "Zusammenfassung fehlgeschlagen.", systemImage: "exclamationmark.circle")
                    .foregroundStyle(CockpitSignal.actionText).textSelection(.enabled)
            case .cancelled:
                Label("Generierung abgebrochen.", systemImage: "stop.circle").foregroundStyle(CockpitSignal.secondary)
            case .completed:
                ScrollView {
                    CockpitMarkdownView(result.text ?? "")
                        .font(.body).lineSpacing(3).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, 8)
                }
                .frame(minHeight: 140, idealHeight: 260, maxHeight: .infinity)
                Divider()
                metadata
            }
        }
        .padding(CockpitSpacing.large)
        .cockpitSignalSurface(radius: CockpitRadius.panel)
    }

    private var metadata: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 5) {
                Text("\(result.provider) · \(result.account) · \(result.model)")
                Text("Verlaufsstand: \(result.capturedAt.formatted()) · \(result.messageCount) Nachrichten")
                Text(result.scope ?? "Begrenzter jüngster Verlauf")
                Text("Mindestens \(result.omittedMessageCount) ältere Nachrichten nicht enthalten.")
            }
            .font(.caption).foregroundStyle(CockpitSignal.secondary).textSelection(.enabled)
            .padding(.top, 6)
        } label: {
            Text(result.createdAt.map { "Erstellt \($0.formatted()) · Umfang anzeigen" } ?? "Umfang anzeigen")
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
        }
    }
}
