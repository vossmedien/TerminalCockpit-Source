import CoreDomain
import DesignSystem
import SessionInsightFeature
import SwiftUI

/// One native selectable document, shared by the sidebar quick chat and full orchestrator chat.
struct OrchestrationChatTranscript: View {
    let messages: [OrchestrationChatMessage]
    let isAnswering: Bool
    let entryProject: (UUID) -> String?
    let perform: @MainActor (CockpitMarkdownAction, UUID?) async -> Bool
    var reply: ((OrchestrationChatMessage) -> Void)?
    var searchMessageID: UUID?
    var searchQuery = ""
    @Environment(\.orchestrationOpenSession) private var openSession

    var body: some View {
        OrchestrationSelectableChat(
            messages: messages, isAnswering: isAnswering, entryProject: entryProject, perform: perform,
            openSession: openSession?.open,
            reply: reply, searchMessageID: searchMessageID, searchQuery: searchQuery,
        )
    }
}

struct OrchestrationChatAvatar: View {
    let role: OrchestrationChatMessage.Role

    var body: some View {
        Image(systemName: role == .user ? "person.fill" : "sparkles")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(role == .user ? CockpitSignal.info : CockpitSignal.review)
            .frame(width: 26, height: 26)
            .background(CockpitSignal.surfaceRaised, in: Circle())
            .accessibilityHidden(true)
    }
}
