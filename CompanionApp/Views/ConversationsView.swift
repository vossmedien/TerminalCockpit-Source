import CompanionAPI
import SwiftUI

/// Everyone to talk to: the orchestrator first, then every project's lead, newest conversation up.
struct ConversationsView: View {
    @Environment(CompanionSync.self) private var sync
    @State private var query = ""

    private var projects: [CompanionProjectCoordinationSnapshot] {
        (sync.orchestrator?.projects ?? [])
            .filter { CompanionSearch.matches(query, in: [$0.title]) }
            .sorted { first, second in
                let order = (
                    lastMessage(of: first)?.createdAt ?? .distantPast,
                    lastMessage(of: second)?.createdAt ?? .distantPast,
                )
                return order.0 == order.1
                    ? first.title.localizedStandardCompare(second.title) == .orderedAscending : order.0 > order.1
            }
    }

    var body: some View {
        List {
            if query.isEmpty, let orchestrator = sync.orchestrator, orchestrator.isEnabled {
                Section { OrchestratorControlRow(orchestrator: orchestrator) }
            }
            Section {
                if CompanionSearch.matches(query, in: [String(localized: "Orchestrator")]) {
                    row(.orchestrator, last: sync.lastOrchestratorLine)
                }
                ForEach(projects) { project in
                    row(.lead(project.id), last: lastMessage(of: project)?.bodyText)
                }
            }
        }
        .signalList()
        .searchable(text: $query, prompt: "Gespräch suchen")
        .navigationTitle("Gespräche")
        .navigationDestination(for: CompanionRecipient.self) { recipient in
            switch recipient {
            case .orchestrator: OrchestratorView()
            case let .lead(id): ProjectCoordinatorView(projectID: id).id(id)
            }
        }
        .refreshable { await sync.refresh() }
    }

    private func lastMessage(of project: CompanionProjectCoordinationSnapshot) -> CompanionChatMessage? {
        sync.sortedChat.last {
            ($0.targetBinding?.projectID ?? $0.projectRequest?.projectID) == project.id
                && ($0.targetBinding?.projectPath ?? $0.projectRequest?.projectPath) == project.projectPath
        }
    }

    private func row(_ recipient: CompanionRecipient, last: String?) -> some View {
        NavigationLink(value: recipient) {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(sync.fill(of: recipient))
                    .frame(width: 36, height: 36)
                    .overlay {
                        Text(String(sync.name(of: recipient).prefix(1)).uppercased())
                            .font(.signal(.headline)).foregroundStyle(sync.onFill(of: recipient))
                    }
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: sync.name(of: recipient)).font(.headline).compactLine()
                    Text(verbatim: last
                        .map(OrchestratorView.withoutImageNote) ?? String(localized: "Noch keine Nachricht"))
                        .font(.subheadline).foregroundStyle(Theme.secondary).compactLine()
                }
            }
            .frame(minHeight: 48)
        }
        .listRowBackground(Theme.surface)
        .accessibilityIdentifier("conversation." + recipient.id)
    }
}

extension CompanionSync {
    /// The newest line of the orchestrator's own conversation, not of a project's.
    var lastOrchestratorLine: String? {
        sortedChat.last { $0.targetBinding == nil && $0.projectRequest == nil && !$0.isInformational }?.bodyText
    }
}
