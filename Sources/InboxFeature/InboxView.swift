import AutomationDomain
import DesignSystem
import SwiftUI

/// Live delivery status for a directly answerable Inbox entry (TC#289).
public enum InboxDirectAnswerStatus: Equatable, Sendable {
    case delivering(option: String)
    case delivered(option: String)
    case failed(reason: String)

    public var isDelivering: Bool {
        if case .delivering = self {
            return true
        }
        return false
    }

    public var isDelivered: Bool {
        if case .delivered = self {
            return true
        }
        return false
    }

    public var label: String {
        switch self {
        case .delivering: "wird übergeben"
        case .delivered: "zugestellt"
        case let .failed(reason): "nicht zugestellt: \(reason)"
        }
    }
}

public struct InboxView: View {
    @Bindable var controller: InboxController
    @State private var filter = InboxQuery.Filter.decisions
    @State private var search = ""
    @State private var selectedID: String?
    @State private var detailID: String?
    @State private var selectedItem: InboxItem?
    private let sourceContext: InboxSourceContext
    private let decisionOverlay: InboxDecisionOverlay
    private let openSource: @MainActor (InboxEvent) -> Void
    private let answerOptions: @MainActor (InboxItem) -> [String]
    private let answerStatus: @MainActor (InboxItem) -> InboxDirectAnswerStatus?
    private let answerItem: (@MainActor (InboxItem, String) -> Void)?

    public init(
        controller: InboxController, sourceContext: InboxSourceContext = .init(),
        decisionOverlay: InboxDecisionOverlay = .init(),
        openSource: @escaping @MainActor (InboxEvent) -> Void,
        answerOptions: @escaping @MainActor (InboxItem) -> [String] = { _ in [] },
        answerStatus: @escaping @MainActor (InboxItem) -> InboxDirectAnswerStatus? = { _ in nil },
        answerItem: (@MainActor (InboxItem, String) -> Void)? = nil,
    ) {
        self.controller = controller
        self.sourceContext = sourceContext
        self.decisionOverlay = decisionOverlay
        self.openSource = openSource
        self.answerOptions = answerOptions
        self.answerStatus = answerStatus
        self.answerItem = answerItem
        _filter = State(initialValue: controller.query.filter)
        _search = State(initialValue: controller.query.search)
    }

    private var sortsByImpact: Bool {
        filter == .decisions || filter == .attention
    }

    private var displayedItems: [InboxItem] {
        sortsByImpact
            ? InboxDecisionOverlay.sortByImpact(controller.items, blockedCounts: decisionOverlay.blockedCounts)
            : controller.items
    }

    private var waitingCount: Int {
        InboxDecisionOverlay.waitingCount(in: controller.items, override: decisionOverlay.waitingCount)
    }

    public var body: some View {
        VStack(spacing: 0) {
            InboxWaitingHeader(waiting: waitingCount, showsImpactSort: sortsByImpact)
            InboxFilterBar(
                filter: $filter, search: $search, isUpdating: controller.isUpdating,
                refresh: { Task { await controller.refresh() } },
            )
            Rectangle().fill(CockpitSignal.stroke).frame(height: 1)
            HSplitView {
                list.frame(minWidth: 260, idealWidth: 340)
                if let item = selectedItem {
                    detailView(for: item)
                        .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    CockpitSignalEmptyState(
                        String(localized: "Mitteilung auswählen", bundle: .main), systemImage: "tray",
                        message: String(
                            localized: "Auch ignorierte Mitteilungen findest du unter „Alle“.", bundle: .main,
                        ),
                    ).frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if let error = controller.error {
                errorBanner(error)
            }
            if let message = controller.batchMessage {
                Text(verbatim: message).font(.caption).foregroundStyle(CockpitSignal.secondary).padding(.horizontal)
            }
            pageActions
            footer
        }
        .frame(minWidth: 720, minHeight: 440)
        .task(id: filter.rawValue + "|" + search) {
            selectedID = nil
            detailID = nil
            selectedItem = nil
            controller.query.filter = filter
            controller.query.search = search
            controller.query.offset = 0
            await controller.refresh()
        }
        .onChange(of: selectedID) { _, id in
            guard let id else { return }
            detailID = id
            selectedItem = controller.items.first(where: { $0.id == id })
            guard let item = selectedItem, item.isUnread else { return }
            Task { await controller.markRead(item) }
        }
        .task(id: (detailID ?? "") + controller.contentChangeID.uuidString) {
            guard let id = detailID else { return }
            do {
                let current = try await controller.item(id: id)
                guard !Task.isCancelled, detailID == id else { return }
                selectedItem = current
            } catch {
                // Keep the last readable snapshot when a refresh is temporarily unavailable.
            }
        }
    }

    @ViewBuilder private var list: some View {
        let items = displayedItems
        if items.isEmpty, controller.isLoading {
            VStack(spacing: CockpitSpacing.small) {
                ProgressView()
                Text(String(localized: "Mitteilungen werden geladen …", bundle: .main))
                    .font(.callout)
                    .foregroundStyle(CockpitSignal.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if items.isEmpty {
            CockpitSignalEmptyState(
                String(localized: "Keine Treffer", bundle: .main), systemImage: "tray",
                message: filter == .all ? nil
                    : String(localized: "Auch ignorierte Mitteilungen findest du unter „Alle“.", bundle: .main),
            )
        } else {
            List(items, selection: $selectedID) { item in
                InboxRow(
                    item: item,
                    source: sourceContext.label(for: item.event.source),
                    shortID: decisionOverlay.shortIDs[item.id],
                    blockedCount: decisionOverlay.blockedCounts[item.id] ?? 0,
                ).tag(item.id)
            }
            .scrollContentBackground(.hidden)
        }
    }

    private func errorBanner(_ error: String) -> some View {
        VStack(spacing: 0) {
            Rectangle().fill(CockpitSignal.stroke).frame(height: 1)
            HStack(spacing: CockpitSpacing.small) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(CockpitSignal.actionText)
                    .accessibilityHidden(true)
                Text(verbatim: "\(error) — Mit „Erneut laden“ erneut versuchen.")
                    .font(.callout)
                    .foregroundStyle(CockpitSignal.actionText)
                    .textSelection(.enabled)
                Spacer(minLength: CockpitSpacing.small)
                Button(String(localized: "Erneut laden", bundle: .main)) {
                    Task { await controller.refresh() }
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                .disabled(controller.isLoading || controller.isUpdating)
            }
            .padding(.horizontal, CockpitSpacing.large)
            .padding(.vertical, CockpitSpacing.small)
            .background(CockpitSignal.surface)
        }
    }

    private var pageActions: some View {
        HStack {
            Button("Seite gelesen (\(controller.pageActionCount(.markRead)))") {
                Task { await controller.updateLoadedPage(.markRead) }
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            .disabled(!controller.canUpdateLoadedPage || controller.pageActionCount(.markRead) == 0)
            Button("Erledigte archivieren (\(controller.pageActionCount(.archiveResolved)))") {
                Task { await controller.updateLoadedPage(.archiveResolved) }
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            .disabled(!controller.canUpdateLoadedPage || controller.pageActionCount(.archiveResolved) == 0)
            Spacer()
        }.padding(.horizontal).padding(.top, 8)
    }

    private var footer: some View {
        HStack {
            if controller.isLoading {
                ProgressView().scaleEffect(0.6).frame(width: 16, height: 16)
            }
            Text("\(controller.items.count) Mitteilungen auf dieser Seite").font(.caption)
                .foregroundStyle(CockpitSignal.secondary)
            Spacer()
            Button(String(localized: "Zurück", bundle: .main)) {
                controller.query.offset = max(0, controller.query.offset - controller.query.limit)
                Task { await controller.refresh() }
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            .disabled(controller.query.offset == 0 || controller.isLoading || controller.isUpdating)
            Button(String(localized: "Weitere", bundle: .main)) {
                controller.query.offset += controller.query.limit
                Task { await controller.refresh() }
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            .disabled(!controller.hasMore || controller.isLoading || controller.isUpdating)
        }.padding(.horizontal, CockpitSpacing.large).padding(.vertical, CockpitSpacing.small + 2)
    }
}

private extension InboxView {
    func detailView(for item: InboxItem) -> some View {
        let submit: (@MainActor (String) -> Void)? = if let handler = answerItem {
            { @MainActor option in handler(item, option) }
        } else {
            nil
        }
        return InboxDetailView(
            item: item,
            controller: controller,
            sourceContext: sourceContext,
            shortID: decisionOverlay.shortIDs[item.id],
            blockedCount: decisionOverlay.blockedCounts[item.id] ?? 0,
            answerOptions: answerOptions(item),
            answerStatus: answerStatus(item),
            answer: submit,
            openSource: openSource,
        )
    }
}
