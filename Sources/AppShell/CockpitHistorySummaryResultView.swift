import AppKit
import CockpitInboxFeature
import DesignSystem
import SwiftUI

struct CockpitHistorySummaryResultView: View {
    let result: CockpitHistorySummaryController.Result
    let open: (CockpitSessionHistoryItem.Source) -> Void
    @State private var expanded = false
    @State private var showsSources = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Letzte Arbeiten", systemImage: "text.badge.star").font(.headline)
                Text("\(result.snapshot.contributingSourceCount) Sessions").foregroundStyle(CockpitSignal.secondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(result.markdown, forType: .string)
                } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(CockpitIconButtonStyle()).help("Zusammenfassung kopieren")
                    .accessibilityLabel("Zusammenfassung kopieren")
                Button { expanded.toggle() } label: {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                }.buttonStyle(CockpitIconButtonStyle()).help("Zusammenfassung ein- oder ausklappen")
                    .accessibilityLabel("Zusammenfassung ein- oder ausklappen")
            }
            if expanded {
                ScrollView { CockpitMarkdownView(result.markdown).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(minHeight: 120, maxHeight: 260)
            } else {
                Text(CanvasText.plain(result.markdown) ?? result.markdown).lineLimit(3).textSelection(.enabled)
            }
            HStack {
                Text(RuntimeProviderCatalog.title(.init(rawValue: result.target.provider))
                    + " · \(result.target.account) · \(result.model) · \(result.createdAt.formatted())")
                Spacer()
                Button { showsSources.toggle() } label: {
                    Label("Quellen und Umfang", systemImage: showsSources ? "chevron.up" : "chevron.down")
                }.buttonStyle(CockpitInlineButtonStyle())
            }.font(.caption).foregroundStyle(CockpitSignal.secondary)
            if showsSources {
                sources
            }
        }
        .padding(CockpitSpacing.medium)
        .background(CockpitSignal.surfaceRaised, in: .rect(cornerRadius: CockpitSignal.rowRadius))
    }

    private var sources: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Aus erfasstem Ausschnitt · \(result.snapshot.messageCount) Nachrichten · "
                + "\(result.snapshot.contributingSourceCount) von \(result.snapshot.sources.count) Quellen")
            Text(
                "Erfasst \(result.snapshot.captureStartedAt.formatted()) "
                    + "bis \(result.snapshot.captureFinishedAt.formatted())",
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(result.snapshot.sources, id: \.source.sessionID) { captured in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(captured.source.project + " · " + captured.source.session).fontWeight(.semibold)
                                Text(coverage(captured)).foregroundStyle(CockpitSignal.secondary)
                                Text(captured.scope).foregroundStyle(CockpitSignal.secondary)
                            }
                            Spacer()
                            Button { open(captured.source) } label: { Image(systemName: "arrow.up.right.square") }
                                .buttonStyle(CockpitIconButtonStyle()).help("Quellsession öffnen")
                                .accessibilityLabel("Quellsession öffnen")
                        }
                    }
                }
            }.frame(maxHeight: 160)
        }.font(.caption).textSelection(.enabled)
    }

    private func coverage(_ source: CockpitHistorySummarySnapshot.CapturedSource) -> String {
        if source.excludedByBudget {
            return "Nicht enthalten: gemeinsamer Ausschnitt begrenzt"
        }
        switch source.availability {
        case .captured:
            return "\(source.messages.count) Nachrichten · mindestens \(source.omittedMessagesAtLeast) ältere fehlen"
                + (source.omittedCharactersAtLeast > 0 ? " · Text gekürzt" : "")
        case .noReadableHistory: return "Kein lesbarer Verlauf"
        case .unavailable: return "Quelle nicht verfügbar"
        case .bindingChanged: return "Quellbindung während der Erfassung geändert"
        }
    }
}
