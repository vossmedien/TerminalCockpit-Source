import CockpitInboxFeature
import CodexAPI
import DesignSystem
import Foundation
import SwiftUI

/// A presentation of the existing CLI chat, using its real stored messages and guarded input queue.
struct CockpitChatConversationView: View {
    let source: CockpitSessionHistoryItem.Source
    let read: (CodexVisibleHistoryCursor?) async throws -> CodexVisibleHistoryPage
    let send: (String, CockpitSessionHistoryItem?, UUID) async -> UserInstructionOutcome
    let deliveryState: (UUID) -> UserInstructionState?
    let activity: () -> SidebarSessionActivity
    let openSession: (CockpitSessionHistoryItem.Source) -> Void
    var draftKey: String?
    @State private var history = CockpitChatConversationHistory()
    @State private var readTask: Task<Void, Never>?
    @State private var isSearchingAll = false
    @State private var isSending = false
    @State private var deliveryNotice: String?
    @State private var pendingDelivery: CockpitChatPendingMessage?

    private var draft: CockpitChatDraft {
        CockpitChatDraftStore.draft(for: draftKey
            ?? CockpitChatDraftStore.sessionKey(source.sessionID, account: source.accountID))
    }

    private var replyItem: CockpitSessionHistoryItem? {
        if case let .session(item) = draft.reply {
            return item
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            CockpitChatSearchBar(
                query: Binding(get: { history.query }, set: setQuery),
                position: max(0, history.matches.count - 1 - history.position),
                count: history.matches.count, move: history.move, submit: searchEarlier,
            ).padding(.horizontal, 12).padding(.bottom, 6)
            historyControls
            Divider()
            if history.visible.isEmpty {
                CockpitSignalEmptyState(
                    String(localized: "Noch kein lesbarer Verlauf", bundle: .main),
                    systemImage: "bubble.left.and.text.bubble.right",
                )
            } else {
                CockpitSessionHistoryTranscript(
                    items: history.visible, open: openSession,
                    reply: { draft.reply = .session($0) },
                    searchMessageID: history.selectedID, searchQuery: history.query,
                )
            }
            if let notice = deliveryNotice ?? history.notice {
                Text(notice).font(.caption).foregroundStyle(CockpitSignal.secondary).textSelection(.enabled).padding(8)
            }
            if let pendingDelivery {
                CockpitChatPendingDeliveryView(message: pendingDelivery, read: deliveryState, activity: activity()) {
                    self.pendingDelivery = nil
                    refresh()
                }
            }
            Divider()
            OrchestrationChatComposer(
                draft: Binding(get: { draft.text }, set: { draft.text = $0 }),
                isSending: isSending, dictation: nil, send: submit,
                reply: replyItem.map { item in
                    .init(
                        title: String(localized: "Antwort an \(source.session) · \(item.origin.title)", bundle: .main),
                        text: item.markdown,
                    ) {
                        draft.reply = nil
                    }
                }, recipient: source.session,
            )
        }
        .task { load(all: false) }
        .onDisappear { readTask?.cancel() }
        .onChange(of: activity()) { previous, current in
            if previous == .working, current != .working, history.query.isEmpty, !isSearchingAll {
                refresh()
            }
        }
        // The transcript is the flexible part of a project-lead sheet. This keeps the composer
        // anchored to the lower edge instead of leaving unused sheet space around the chat.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var header: some View {
        HStack(spacing: CockpitSpacing.small) {
            VStack(alignment: .leading, spacing: 2) {
                Text(source.session).font(.cockpitSignal(.headline)).foregroundStyle(CockpitSignal.paper)
                Text("Chatverlauf · \(source.account ?? source.provider)")
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
            Spacer()
            Button("Session öffnen", systemImage: "terminal") { openSession(source) }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
            Button("Erneut lesen", systemImage: "arrow.clockwise") { refresh() }
                .labelStyle(.iconOnly).buttonStyle(CockpitIconButtonStyle())
                .help(String(localized: "Erneut lesen", bundle: .main))
                .disabled(history.isLoading)
        }.padding(12)
    }

    private var historyControls: some View {
        HStack(spacing: 8) {
            Text(historyCoverage)
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
            Spacer(minLength: 4)
            if history.isLoading {
                // A 16-pt spinner; the Signal styles carry their own heights instead of a control size.
                ProgressView().scaleEffect(0.5).frame(width: 16, height: 16)
                Button("Lesen abbrechen") { readTask?.cancel() }
            } else if !history.isComplete {
                Button(history.query.nonEmptyTrimmed == nil
                    ? String(localized: "Ältere laden", bundle: .main)
                    : String(localized: "Gesamten Verlauf durchsuchen", bundle: .main)) {
                        load(all: history.query.nonEmptyTrimmed != nil)
                    }
            }
            if history.items.count > 100, history.query.isEmpty {
                Button("Ältere anzeigen", systemImage: "chevron.up") {
                    history.windowOffset = min(max(0, history.items.count - 100), history.windowOffset + 100)
                }.labelStyle(.iconOnly).buttonStyle(CockpitIconButtonStyle())
                    .help(String(localized: "Ältere anzeigen", bundle: .main))
                    .disabled(history.windowOffset >= history.items.count - 100)
                Button("Neuere anzeigen", systemImage: "chevron.down") {
                    history.windowOffset = max(0, history.windowOffset - 100)
                }.labelStyle(.iconOnly).buttonStyle(CockpitIconButtonStyle())
                    .help(String(localized: "Neuere anzeigen", bundle: .main))
                    .disabled(history.windowOffset == 0)
            }
        }.buttonStyle(CockpitSignalCapsuleButtonStyle()).padding(.horizontal, 12).padding(.bottom, 6)
    }

    private var historyCoverage: String {
        guard history.hasLoaded else { return String(localized: "Verlauf noch nicht gelesen", bundle: .main) }
        return history.isComplete
            ? String(localized: "\(history.items.count) Nachrichten · Verlauf vollständig gelesen", bundle: .main)
            : String(localized: "\(history.items.count) Nachrichten geladen · älterer Verlauf verfügbar", bundle: .main)
    }

    private func setQuery(_ text: String) {
        history.query = text
        if isSearchingAll {
            readTask?.cancel()
        }
    }

    private func load(all: Bool, resets: Bool = false) {
        let previous = readTask
        previous?.cancel()
        readTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            if resets {
                history.reset()
            }
            isSearchingAll = all
            defer { isSearchingAll = false }
            await history.load(source: source, all: all, read: read)
        }
    }

    private func searchEarlier() {
        if history.query.nonEmptyTrimmed != nil, !history.isComplete {
            load(all: true)
        } else {
            history.move(1)
        }
    }

    private func refresh() {
        load(all: false, resets: true)
    }

    private func submit(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let recipientDraft = draft
        let reply = replyItem
        recipientDraft.reply = nil; isSending = true
        Task {
            let id = UUID()
            let outcome = await send(text, reply, id)
            isSending = false
            pendingDelivery = CockpitChatPendingMessage(
                outcome: outcome, text: CockpitChatReplyPayload.make(text, reply: reply),
            )
            switch outcome {
            case .delivered:
                deliveryNotice = String(localized: "Zugestellt", bundle: .main)
                refresh()
            case .waitingForFreeInput: deliveryNotice = UserInstructionOutcome.waitingDetail
            case .awaitingAcceptance: deliveryNotice = UserInstructionOutcome.acceptanceDetail
            case let .deliveryUnclear(_, detail): deliveryNotice = detail
            case let .failed(detail):
                deliveryNotice = detail
                recipientDraft.text = recipientDraft.text.isEmpty ? text : text + "\n\n" + recipientDraft.text
                if recipientDraft.reply == nil {
                    recipientDraft.reply = reply.map(CockpitChatDraft.Reply.session)
                }
            }
        }
    }
}
