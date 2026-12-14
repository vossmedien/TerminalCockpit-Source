import CockpitInboxFeature
import CodexAPI
import CoreDomain
import DesignSystem
import Foundation
import SwiftUI

// Lead input stays durable while a bound native turn works. A disconnected binding is not presented as sendable.
// swiftlint:disable:next type_name
struct CockpitProjectLeadConversationPresentation: View {
    enum InputAvailability: Equatable {
        case ready
        /// Not ready yet; messages are kept durably and delivered once when the lead is.
        case queued(String)
        case waiting(String)

        var allowsSending: Bool {
            if case .waiting = self {
                return false
            }
            return true
        }
    }

    let source: CockpitSessionHistoryItem.Source
    let inputAvailability: InputAvailability
    let read: (CodexVisibleHistoryCursor?) async throws -> CodexVisibleHistoryPage
    let send: (String, CockpitSessionHistoryItem?, UUID) async -> UserInstructionOutcome
    let deliveryState: (UUID) -> UserInstructionState?
    let activity: () -> SidebarSessionActivity
    let pendingRecords: () -> [NativeInstructionRecord]
    let openSession: (CockpitSessionHistoryItem.Source) -> Void
    let draftKey: String

    @State var history = CockpitChatConversationHistory()
    @State var readTask: Task<Void, Never>?
    @State var isSearchingAll = false
    @State var isSending = false
    @State var deliveryNotice: String?
    @State var pendingDelivery: CockpitChatPendingMessage?
    @State private var showsSearch = false

    var draft: CockpitChatDraft {
        CockpitChatDraftStore.draft(for: draftKey)
    }

    var replyItem: CockpitSessionHistoryItem? {
        guard case let .session(item) = draft.reply else { return nil }
        return item
    }

    private var projectedPending: [CockpitSessionHistoryItem] {
        Self.projectedPending(source: source, records: pendingRecords(), history: history.items)
    }

    private var transcriptItems: [CockpitSessionHistoryItem] {
        CockpitSessionHistoryItem.recent(history.visible + projectedPending)
    }

    private var isNativeTurnActive: Bool {
        switch activity() {
        case .working, .background: true
        default: false
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if showsSearch {
                CockpitChatSearchBar(
                    query: Binding(get: { history.query }, set: setQuery),
                    position: max(0, history.matches.count - 1 - history.position),
                    count: history.matches.count, move: history.move, submit: searchEarlier,
                    focusesOnAppear: true,
                ).padding(.horizontal, 12).padding(.bottom, 6)
            }
            historyControls
            Divider()
            transcript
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
            composer
        }
        .task { load(all: false) }
        .onDisappear { readTask?.cancel() }
        .onChange(of: Self.historyRefreshKey(pendingRecords())) {
            if history.query.isEmpty, !isSearchingAll {
                refresh()
            }
        }
        .onChange(of: activity()) { previous, current in
            if previous == .working, current != .working, history.query.isEmpty, !isSearchingAll {
                refresh()
            }
        }
    }

    private var header: some View {
        HStack(spacing: CockpitSpacing.xSmall) {
            Text(source.session).font(.cockpitSignal(.subheadline)).foregroundStyle(CockpitSignal.paper)
                .help(source.account ?? source.provider)
            Spacer()
            Button("Session öffnen", systemImage: "terminal") { openSession(source) }
                .help("Session öffnen")
            Button("Erneut lesen", systemImage: "arrow.clockwise") { refresh() }
                .help("Erneut lesen")
                .disabled(history.isLoading)
            Button("Im Verlauf suchen", systemImage: "magnifyingglass") {
                showsSearch.toggle()
                if !showsSearch {
                    setQuery("")
                }
            }
            .buttonStyle(CockpitIconButtonStyle(isActive: showsSearch)).help("Im Verlauf suchen (⌘F)")
            .keyboardShortcut("f", modifiers: .command)
            .accessibilityIdentifier("chat.history.search.toggle")
        }
        .labelStyle(.iconOnly).buttonStyle(CockpitIconButtonStyle())
        .padding(.horizontal, 12).padding(.vertical, CockpitSpacing.small)
    }

    @ViewBuilder
    private var transcript: some View {
        if transcriptItems.isEmpty {
            CockpitSignalEmptyState(
                historyUnavailableTitle, systemImage: "bubble.left.and.text.bubble.right",
                message: historyUnavailableDetail,
            )
        } else {
            CockpitSessionHistoryTranscript(
                items: transcriptItems, open: openSession,
                reply: { draft.reply = .session($0) }, searchMessageID: history.selectedID, searchQuery: history.query,
            )
        }
    }

    private var historyUnavailableTitle: String {
        if isNativeTurnActive {
            return String(localized: "Nativer Turn aktiv · lesbarer Verlauf steht noch aus", bundle: .main)
        }
        if history.notice != nil {
            return String(localized: "Verlauf derzeit nicht lesbar", bundle: .main)
        }
        return String(localized: "Noch kein lesbarer Verlauf", bundle: .main)
    }

    // swiftformat:disable all
    private var historyUnavailableDetail: String {
        if isNativeTurnActive {
            // swiftlint:disable:next line_length
            return String(localized: "Der laufende Turn hat noch keinen lesbaren Verlauf geliefert. Wartende Nachrichten stehen unten als Queue.", bundle: .main)
        }
        if history.notice != nil {
            // swiftlint:disable:next line_length
            return String(localized: "Der native Verlauf konnte noch nicht gelesen werden. Wartende Nachrichten bleiben sichtbar.", bundle: .main)
        }
        // swiftlint:disable:next line_length
        return String(localized: "Hier erscheinen native Nachrichten und wartende Aufträge, sobald sie verfügbar sind.", bundle: .main)
    }
    // swiftformat:enable all

    private var historyControls: some View {
        HStack(spacing: 8) {
            Text(historyCoverage).font(.caption).foregroundStyle(CockpitSignal.secondary)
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
        }.buttonStyle(CockpitSignalCapsuleButtonStyle()).padding(.horizontal, 12).padding(.bottom, 6)
    }

    private var historyCoverage: String {
        if history.notice != nil {
            return String(localized: "Verlauf derzeit nicht lesbar", bundle: .main)
        }
        guard history.hasLoaded else { return String(localized: "Verlauf noch nicht gelesen", bundle: .main) }
        if history.items.isEmpty && isNativeTurnActive {
            return String(localized: "Nativer Turn aktiv · lesbarer Verlauf steht noch aus", bundle: .main)
        }
        return history.isComplete
            ? String(localized: "\(history.items.count) Nachrichten · Verlauf vollständig gelesen", bundle: .main)
            : String(localized: "\(history.items.count) Nachrichten geladen · älterer Verlauf verfügbar", bundle: .main)
    }

    @ViewBuilder
    private var composer: some View {
        if let reason = inputNotice {
            Text(reason).font(.caption).foregroundStyle(CockpitSignal.secondary)
                .padding(.horizontal, 12).padding(.top, 8)
        }
        OrchestrationChatComposer(
            draft: draft.textBinding, isSending: isSending, dictation: nil, send: submit,
            reply: replyItem.map { item in
                .init(
                    title: String(localized: "Antwort an \(source.session) · \(item.origin.title)", bundle: .main),
                    text: item.markdown,
                ) { draft.reply = nil }
            }, recipient: source.session, isSendEnabled: inputAvailability.allowsSending,
            requestsFocus: !showsSearch,
            placeholder: inputAvailability.allowsSending ? nil
                : String(localized: "Nachricht vorbereiten …", bundle: .main),
        )
    }

    private var inputNotice: String? {
        switch inputAvailability {
        case let .waiting(reason), let .queued(reason): reason
        case .ready: isNativeTurnActive ? String(
                localized: "Nachrichten werden sicher vorgemerkt und nach Ende des laufenden Turns zugestellt.",
                bundle: .main,
            ) : nil
        }
    }
}
