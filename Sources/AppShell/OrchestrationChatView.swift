import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI
import VoiceConversationAPI
import VoiceConversationFeature

/// The conversation with the orchestrator, as a full-height inspector: who wrote what and when,
/// Markdown answers with buttons, copy, a multi-line composer and dictation.
struct OrchestrationChatView: View {
    let controller: OrchestrationController
    /// Kept for callers that also present a resume control; direct chat itself does not start automation.
    var resume: (() async -> Void)?
    var dictation: OrchestratorDictation?
    /// Opens a session by project or session title, for `cockpit://oeffnen` buttons.
    var openSession: (String) -> Void = { _ in }
    /// The project an entry belongs to, for messages about a timeline entry.
    var entryProject: (UUID) -> String? = { _ in nil }
    var hide: (() -> Void)?
    var voiceTargets: [VoiceConversationTarget] = []
    var executeVoice: (@MainActor (VoiceBackendRequest) async -> VoiceBackendReply)?
    /// Set by the Agents page (TC#134): its header owns the menu, so the chat shows neither its own head
    /// nor the channel switch. The quick chat leaves it nil and keeps both.
    var chrome: OrchestrationChatChrome?
    /// While the page answers a session's question, the composer writes to that session instead.
    var redirect: OrchestrationChatRedirect?
    var aboveComposer: AnyView?
    @State private var ownChrome = OrchestrationChatChrome()
    @State private var opensAccountsAfterVoice = false

    var ui: OrchestrationChatChrome {
        chrome ?? ownChrome
    }

    private var isPage: Bool {
        chrome != nil
    }

    var showsInternal: Bool {
        get { ui.showsInternal }
        nonmutating set { ui.showsInternal = newValue }
    }

    private var chatDraft: CockpitChatDraft {
        let account = controller.state.settings.orchestratorAccountID?.rawValue.uuidString ?? "unconfigured"
        return CockpitChatDraftStore.draft(for: "orchestrator|" + account)
    }

    private var draft: String {
        get { chatDraft.text }
        nonmutating set { chatDraft.text = newValue }
    }

    private var selectedReply: OrchestrationChatQuote? {
        get {
            if case let .orchestrator(quote) = chatDraft.reply {
                return quote
            }
            return nil
        }
        nonmutating set { chatDraft.reply = newValue.map(CockpitChatDraft.Reply.orchestrator) }
    }

    var body: some View {
        @Bindable var ui = ui
        return VStack(spacing: 0) {
            if !isPage {
                header
                channelPicker
                Divider()
            }
            if conversation.isEmpty, !isAnswering {
                emptyState
            } else {
                OrchestrationChatHistory(
                    messages: conversation, isAnswering: isAnswering,
                    entryProject: entryProject, perform: perform, reply: prepareReply,
                    showsSearch: !isPage || ui.showsSearch,
                    closeSearch: isPage ? { ui.showsSearch = false } : nil,
                )
                .id(showsInternal)
            }
            if !isPage {
                Divider()
            }
            footer
        }
        .cockpitSheet(isPresented: $ui.showsVoiceConversation, onDismiss: voiceDidDismiss) {
            if let executeVoice {
                CockpitVoiceConversationView(
                    targets: voiceTargets, execute: executeVoice,
                    manageCredentials: { opensAccountsAfterVoice = true },
                )
            }
        }
        .confirmationDialog(
            String(localized: "Beide Chatansichten leeren?", bundle: .main),
            isPresented: $ui.confirmsClearing,
        ) {
            Button(String(localized: "Verlauf leeren", bundle: .main), role: .destructive) {
                Task { await controller.clearChat() }
            }
        } message: {
            Text(String(
                localized: """
                Dein Chat und die interne Kommunikation werden geleert. \
                Der Orchestrator vergisst die gemeinsamen Absprachen.
                """,
                bundle: .main,
            ))
        }
    }

    @ViewBuilder private var footer: some View {
        if showsInternal {
            Button("Zum direkten Chat", systemImage: "bubble.left.and.text.bubble.right") {
                showsInternal = false
            }
            .padding(12)
        } else {
            VStack(spacing: 12) {
                if let aboveComposer {
                    aboveComposer
                }
                OrchestrationChatComposer(
                    draft: redirect?.draft ?? chatDraft.textBinding, isSending: false,
                    // The orchestrator's dictation never feeds a session: redirected, the composer
                    // dictates on its own lane, which names the session.
                    dictation: redirect == nil ? dictation : nil, send: redirect?.send ?? send,
                    reply: redirect == nil ? replyPreview : nil,
                    recipient: redirect?.recipient ?? String(localized: "Orchestrator", bundle: .main),
                    placeholder: pagePlaceholder,
                    showsRecipient: isPage,
                    // The paused page's "Fortsetzen" is its one coral action.
                    sendsAsMainAction: !(isPage && controller.isPaused),
                )
            }
            // The composer and the card share the transcript's readable column.
            .frame(maxWidth: isPage ? OrchestrationChatBubbleTextView.readableWidth + 32 : nil)
            .frame(maxWidth: .infinity)
        }
    }

    /// The page names the recipient in a pill beside the field, so the placeholder does not repeat it.
    private var pagePlaceholder: String? {
        guard isPage else { return nil }
        return redirect == nil
            ? String(localized: "Nachricht schreiben …", bundle: .main)
            : String(localized: "Eigene Antwort schreiben …", bundle: .main)
    }

    private func voiceDidDismiss() {
        guard opensAccountsAfterVoice else { return }
        opensAccountsAfterVoice = false
        CockpitAPIAccountNavigation.openAccounts?()
    }

    @ViewBuilder private var emptyState: some View {
        if isPage, !showsInternal {
            OrchestrationChatWelcome { text in
                redirect?.cancel()
                draft = text
            }
        } else {
            plainEmptyState
        }
    }

    private var plainEmptyState: some View {
        CockpitSignalEmptyState(
            showsInternal ? String(localized: "Keine internen Meldungen", bundle: .main)
                : String(localized: "Noch keine Nachrichten", bundle: .main),
            systemImage: "bubble.left.and.text.bubble.right",
            message: showsInternal
                ? String(localized: "Hier erscheinen Agentenmeldungen, Übergaben und interne Antworten.", bundle: .main)
                : String(
                    localized: """
                    Frag nach dem Stand, setze Prioritäten oder gib eine Anweisung – \
                    per Tastatur oder Diktat.
                    """,
                    bundle: .main,
                ),
        )
    }

    var isAnswering: Bool {
        controller.isRespondingToChat(provenance: showsInternal ? .externalAgentInformation : nil)
    }

    private var conversation: [OrchestrationChatMessage] {
        OrchestrationChatMessage.conversation(in: controller.chatMessages, internal: showsInternal)
    }

    private func perform(_ action: CockpitMarkdownAction, sourceID: UUID?) async -> Bool {
        switch action.kind {
        case let .reply(text):
            guard let sourceID,
                  let source = controller.chatMessages.first(where: { $0.id == sourceID }) else { return false }
            if showsInternal {
                prepareReply(source)
                draft = draft.isEmpty ? text : draft + "\n\n" + text
                return true
            }
            return await send(text, inReplyTo: sourceID)
        case let .openSession(name):
            openSession(name)
            return true
        }
    }
}

private extension OrchestrationChatView {
    func send(_ text: String) {
        guard text.nonEmptyTrimmed != nil else { return }
        let recipientDraft = chatDraft
        let quote = selectedReply
        selectedReply = nil
        Task {
            if await controller.sendChat(text, replyingTo: quote?.id, userQuestion: true) == nil {
                recipientDraft.text = recipientDraft.text.isEmpty ? text : text + "\n\n" + recipientDraft.text
                if recipientDraft.reply == nil {
                    recipientDraft.reply = quote.map(CockpitChatDraft.Reply.orchestrator)
                }
            }
        }
    }

    private func send(_ text: String, inReplyTo: UUID?) async -> Bool {
        guard let response = await controller.sendChat(
            text, inReplyTo: inReplyTo, replyingTo: inReplyTo, userQuestion: true,
        ) else {
            return false
        }
        return response.outcome != .failed
    }

    func prepareReply(_ message: OrchestrationChatMessage) {
        selectedReply = .init(message: message)
        showsInternal = false
        redirect?.cancel()
    }

    var replyPreview: CockpitChatReplyPreview? {
        selectedReply.map { quote in
            .init(title: "Antwort an Orchestrator · \(quote.displayAuthor)", text: quote.text) {
                selectedReply = nil
            }
        }
    }
}

/// What the chat needs from the app's single dictation: its state and how to start it.
struct OrchestratorDictation {
    let controller: VoiceInputController
    let start: () -> Void
}
