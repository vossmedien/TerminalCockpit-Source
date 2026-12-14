import CompanionAPI
import SwiftUI

/// Three tabs and one way in: the bar above them is the same everywhere, only a conversation with
/// its own field takes its place.
struct RootView: View {
    @Environment(CompanionRouter.self) private var router
    @Environment(CompanionSync.self) private var sync
    @Environment(CompanionCommands.self) private var commands
    @State private var composer = ComposerState()

    var body: some View {
        @Bindable var router = router
        @Bindable var composer = composer
        TabView(selection: $router.tab) {
            Tab("Jetzt", systemImage: "bolt.fill", value: CompanionRouter.Tab.now) {
                NavigationStack { NowView() }
            }
            .badge(commands.openQuestions().count { !$0.isTicketQuestion })
            Tab(
                "Gespräche",
                systemImage: "bubble.left.and.bubble.right.fill",
                value: CompanionRouter.Tab.conversations,
            ) {
                NavigationStack(path: $router.conversationPath) { ConversationsView() }
            }
            Tab("Mitteilungen", systemImage: "bell.fill", value: CompanionRouter.Tab.inbox) {
                NavigationStack { InboxTabView() }
            }
            .badge(inboxBadgeCount)
        }
        .composerBar(isEnabled: !router.isInConversation)
        .tabBarMinimizeBehavior(.never)
        // Receipts float over the content without moving it, below the navigation bar, so its
        // toolbar buttons stay reachable while a verdict is shown.
        .overlay(alignment: .top) { DeliveryBanner().padding(.top, 52) }
        .tint(Theme.paper)
        .environment(composer)
        .fullScreenCover(isPresented: $router.showsVoice) { LiveVoiceModeView().preferredColorScheme(.dark) }
        .fullScreenCover(isPresented: $composer.showsDictation) { DictationPanel().environment(composer) }
        .sheet(isPresented: $composer.showsSheet) {
            ComposeSheet().environment(composer).presentationDetents([.large])
        }
        .sheet(isPresented: $router.showsSettings) {
            NavigationStack { SettingsView() }.presentationDragIndicator(.visible)
        }
        .sheet(item: $router.openedSessionID, onDismiss: { router.composesInSession = false }, content: { id in
            NavigationStack { SessionDetailView(sessionID: id) }.environment(composer)
        })
        .sheet(isPresented: Binding(
            get: { router.answeringQuestionID != nil },
            set: {
                if !$0 {
                    router.answeringQuestionID = nil
                }
            },
        )) {
            if let id = router.answeringQuestionID, let question = sync.questions[id] {
                AnswerSheet(question: question).presentationDetents([.medium, .large])
            } else {
                ContentUnavailableView("Schon beantwortet", systemImage: "checkmark.seal")
            }
        }
    }

    /// Inbox unread and actionable questions have separate lists and separate tab badges.
    private var inboxBadgeCount: Int {
        CompanionInboxEvent.openDecisionCount(sync.canonicalInbox, at: Date())
    }
}

private extension View {
    /// iOS 26.0 cannot take the accessory away; there the bar also stays above a conversation.
    @ViewBuilder func composerBar(isEnabled: Bool) -> some View {
        if #available(iOS 26.1, *) {
            tabViewBottomAccessory(isEnabled: isEnabled) { ComposerAccessory() }
        } else {
            tabViewBottomAccessory { ComposerAccessory() }
        }
    }
}

extension UUID: @retroactive Identifiable {
    public var id: UUID {
        self
    }
}
