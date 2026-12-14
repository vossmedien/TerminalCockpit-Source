import CockpitInboxFeature
import CoreDomain
import SwiftUI

struct OrchestrationChatHistory: View {
    let messages: [OrchestrationChatMessage]
    let isAnswering: Bool
    let entryProject: (UUID) -> String?
    let perform: @MainActor (CockpitMarkdownAction, UUID?) async -> Bool
    let reply: (OrchestrationChatMessage) -> Void
    /// The Agents page shows the search row on demand only.
    var showsSearch = true
    var closeSearch: (() -> Void)?
    @State private var query = ""
    @State private var position = 0

    private var matches: [UUID] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        return messages.filter { $0.text.localizedStandardContains(query) }.map(\.id)
    }

    private var selected: UUID? {
        matches.isEmpty ? nil : matches[min(position, matches.count - 1)]
    }

    var body: some View {
        VStack(spacing: 0) {
            if showsSearch {
                CockpitChatSearchBar(
                    query: $query,
                    position: min(position, max(0, matches.count - 1)),
                    count: matches.count,
                    move: move,
                    focusesOnAppear: closeSearch != nil,
                    close: closeSearch,
                )
                .padding(.horizontal, 12).padding(.vertical, 6)
                .frame(maxWidth: closeSearch == nil ? nil : OrchestrationChatBubbleTextView.readableWidth + 32)
            }
            OrchestrationChatTranscript(
                messages: messages, isAnswering: isAnswering, entryProject: entryProject, perform: perform,
                reply: reply, searchMessageID: selected, searchQuery: query,
            )
        }
        .onChange(of: query) { position = 0 }
        .onChange(of: showsSearch) { _, shown in
            if !shown {
                query = ""
            }
        }
        .onChange(of: messages) { position = min(position, max(0, matches.count - 1)) }
    }

    private func move(_ direction: Int) {
        guard !matches.isEmpty else { return }
        position = (position + direction + matches.count) % matches.count
    }
}
