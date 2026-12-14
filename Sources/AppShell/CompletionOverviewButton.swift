import AutomationDomain
import CockpitInboxFeature
import DesignSystem
import InboxFeature
import SwiftUI

struct CompletionOverviewButton: View {
    let items: [InboxItem]
    let inbox: InboxController
    let open: (InboxItem) -> Void
    let openInbox: () -> Void
    @State private var showsCompletions = false

    private var visible: [InboxItem] {
        items.filter { $0.id.hasPrefix("completion|") && !$0.disposition.suppressesAttention(at: Date()) }
            .sorted { $0.event.createdAt > $1.event.createdAt }
    }

    var body: some View {
        let unread = visible.filter(\.isUnread).count
        Button { showsCompletions.toggle() } label: {
            Label {
                if unread > 0 {
                    Text(String(localized: "\(unread) fertig", bundle: .main)).bold()
                } else {
                    Text("Abschlüsse")
                }
            } icon: {
                Image(systemName: unread > 0 ? "bell.badge.fill" : "checkmark.circle")
            }
        }
        .tint(unread > 0 ? .blue : .accentColor)
        .help("Abgeschlossene Ziele und gemeldete Ergebnisse")
        .accessibilityIdentifier("completion.overview")
        .cockpitPopover(isPresented: $showsCompletions) { overview }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            Label("Abschlüsse", systemImage: "checkmark.circle.fill").font(.headline).foregroundStyle(.blue)
            if visible.isEmpty {
                Text("Noch keine neuen Abschlüsse.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: CockpitSpacing.medium) {
                        ForEach(Array(visible.prefix(20))) { item in row(item) }
                    }
                }
                .frame(maxHeight: 400)
            }
            Divider()
            Button("Alle Mitteilungen öffnen") {
                showsCompletions = false
                openInbox()
            }
        }
        .padding(CockpitSpacing.large)
        .frame(width: 420)
    }

    private func row(_ item: InboxItem) -> some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
            HStack {
                Image(systemName: item.isUnread ? "circle.fill" : "checkmark").foregroundStyle(.blue)
                Text(item.event.title).font(.headline)
                Spacer()
                Text(item.event.createdAt, style: .time).font(.caption).foregroundStyle(.secondary)
            }
            Text(item.event.body).lineLimit(3).font(.callout).textSelection(.enabled)
            HStack {
                Button("Öffnen") {
                    showsCompletions = false
                    open(item)
                    Task { await inbox.markRead(item) }
                }
                Button("Gelesen") { Task { await inbox.markRead(item) } }.disabled(!item.isUnread)
            }
        }
        .accessibilityElement(children: .contain)
    }
}
