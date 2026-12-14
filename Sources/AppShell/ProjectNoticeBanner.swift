import CoreDomain
import DesignSystem
import Foundation
import SwiftUI

struct ProjectNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    var actionFailed = false
    /// Asks the user to act (e.g. the safe recovery hold): ranked as a decision, without the failure label.
    var needsUser = false
    var openChat: (@MainActor () -> Void)?

    var rank: CockpitNoticeRank {
        actionFailed ? .error : needsUser ? .decision : .hint
    }
}

/// The notices of the window's two slots (`projectNotice`, the project controller's), kept until the user
/// closes them. The slots hold one notice each: the band before showed the first slot over the second, and
/// a newer notice replaced the one still on screen (16.11.2026). The same title and message counts up instead
/// of standing twice.
struct CockpitNoticeQueue {
    struct Entry: Identifiable {
        /// The first notice's ID: stable while later copies fold in.
        let id: UUID
        var notice: ProjectNotice
        var count: Int
        /// Every slot notice folded into this entry; closing it frees the slots that still hold one.
        var noticeIDs: Set<UUID>
        let arrivedAt: Date
    }

    private(set) var entries: [Entry] = []
    private var seen = Set<UUID>()

    mutating func accept(_ notice: ProjectNotice, now: Date = Date()) {
        guard seen.insert(notice.id).inserted else { return }
        if let index = entries.firstIndex(where: {
            $0.notice.title == notice.title && $0.notice.message == notice.message
        }) {
            entries[index].notice = notice
            entries[index].count += 1
            entries[index].noticeIDs.insert(notice.id)
        } else {
            entries.append(Entry(id: notice.id, notice: notice, count: 1, noticeIDs: [notice.id], arrivedAt: now))
        }
    }

    /// The closed entry's notice IDs, so the caller can empty the slots still holding one of them.
    mutating func remove(_ id: UUID) -> Set<UUID> {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return [] }
        return entries.remove(at: index).noticeIDs
    }
}

/// One item of the bottom stack, from either source, in rank order and newest first within a rank.
enum CockpitBottomNoticeItem: Identifiable {
    case project(CockpitNoticeQueue.Entry)
    case start(OrchestrationChatMessage)

    var id: String {
        switch self {
        case let .project(entry): "project-" + entry.id.uuidString
        case let .start(request): "start-" + request.id.uuidString
        }
    }

    var rank: CockpitNoticeRank {
        switch self {
        case let .project(entry): entry.notice.rank
        case let .start(request): NewSessionStartFailurePresentation(request.sessionStart).rank
        }
    }

    var title: String {
        switch self {
        case let .project(entry): entry.notice.title
        case let .start(request): NewSessionStartFailurePresentation(request.sessionStart).title
        }
    }

    /// A start that fails later is a new error to hear, its earlier hint was not.
    var announcement: String {
        id + "-\(rank.rawValue)"
    }

    var date: Date {
        switch self {
        case let .project(entry): entry.arrivedAt
        case let .start(request): request.createdAt
        }
    }

    static func ordered(_ items: [Self]) -> [Self] {
        items.sorted { ($0.rank, $1.date) < ($1.rank, $0.date) }
    }
}

/// Errors, hints, successes and start statuses in the bottom-right corner (board
/// docs/design/2026-11-16-meldungen-signal). It replaces the full-width band under the toolbar, which pushed
/// the whole workspace down whenever a notice came or went.
struct CockpitBottomNotices: View {
    let slots: [ProjectNotice]
    let clearSlots: (Set<UUID>) -> Void
    let starts: [OrchestrationChatMessage]
    let retry: (UUID) -> Void
    @State private var queue = CockpitNoticeQueue()

    var body: some View {
        let items = CockpitBottomNoticeItem.ordered(
            queue.entries.map(CockpitBottomNoticeItem.project)
                + NewSessionStartDismissals.shared.visible(starts).map(CockpitBottomNoticeItem.start),
        )
        CockpitSignalNoticeStack(
            items, edge: .bottom,
            overflowTitle: { String(localized: "+\($0) weitere Meldungen", bundle: .main) },
            card: { item in
                switch item {
                case let .project(entry): projectNotice(entry)
                case let .start(request): NewSessionStartNotice(request: request, retry: retry)
                }
            },
        )
        .padding(CockpitNoticeLayout.inset)
        .onChange(of: slots.map(\.id), initial: true) {
            for notice in slots {
                queue.accept(notice)
            }
        }
        .onChange(of: starts.map(\.id), initial: true) {
            NewSessionStartDismissals.shared.seed(starts)
        }
        .onChange(of: items.map(\.announcement), initial: true) {
            for item in items {
                item.rank.announce(item.title, id: item.announcement)
            }
        }
    }

    private func projectNotice(_ entry: CockpitNoticeQueue.Entry) -> some View {
        let notice = entry.notice
        let close = { clearSlots(queue.remove(entry.id)) }
        return CockpitSignalNotice(
            rank: notice.rank, title: notice.title, message: notice.message, count: entry.count,
            actions: chatActions(notice, close: close), dismiss: close,
        )
    }

    /// "Chat öffnen" closes the notice it answers, as the band's button did.
    private func chatActions(_ notice: ProjectNotice, close: @escaping () -> Void) -> [CockpitNoticeAction] {
        guard let openChat = notice.openChat else { return [] }
        let title = notice.actionFailed
            ? String(localized: "Details im Chat", bundle: .main)
            : String(localized: "Chat öffnen", bundle: .main)
        let action = CockpitNoticeAction(title) {
            close()
            openChat()
        }
        return [action]
    }
}
