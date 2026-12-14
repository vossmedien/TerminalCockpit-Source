import AutomationDomain
import CockpitProjection
import Foundation
import SwiftUI

/// One completion of the inbox area (ADR 0062): an inbox item whose id starts with `completion|`.
struct CockpitInboxRow: CockpitAreaRow {
    let item: InboxItem

    var id: String {
        item.id
    }

    /// The completions the toolbar shows: not hidden, not snoozed at `now`, newest first.
    static func completions(_ items: [InboxItem], now: Date) -> [Self] {
        items.filter { $0.id.hasPrefix("completion|") && !$0.disposition.suppressesAttention(at: now) }
            .sorted { $0.event.createdAt > $1.event.createdAt }
            .map(Self.init(item:))
    }

    /// The next moment a snoozed completion comes back; the area projects again then.
    static func nextReturn(_ items: [InboxItem], after now: Date) -> Date? {
        items.lazy.filter { $0.id.hasPrefix("completion|") && $0.disposition.visibility == .normal }
            .compactMap(\.disposition.snoozedUntil).filter { $0 > now }.min()
    }
}

/// The toolbar's completions from the inbox area while the hub serves the window; the inbox itself
/// (its store, the iPhone mirror, hygiene) is core work and runs regardless. The completions keep no
/// archive: they are in the inbox store and come back with its first pass.
struct CockpitInboxRegion: View {
    let root: CockpitRootView
    let automation: CockpitAutomationCoordinator
    let open: (InboxItem) -> Void
    let openInbox: () -> Void
    @State private var feed = CockpitAreaFeed<CockpitInboxRow>()

    var body: some View {
        CompletionOverviewButton(items: items, inbox: automation.inbox, open: open, openInbox: openInbox)
            .onDisappear { feed.stop() }
    }

    private var items: [InboxItem] {
        guard CockpitProjectionAreas.serves(root) else { return automation.inboxProjection.mirroredItems }
        let projection = automation.inboxProjection
        CockpitProjectionAreas.attach(.inbox, key: true) {
            let items = projection.mirroredItems
            let now = Date()
            CockpitInboxReturn.schedule(at: CockpitInboxRow.nextReturn(items, after: now))
            return CockpitInboxRow.completions(items, now: now)
        }
        feed.start(CockpitProjectionAreas.hub, area: .inbox)
        return feed.rows.map(\.item)
    }
}

/// A snooze that ends is no observable change: one task waits for the earliest return and then
/// invalidates the area.
@MainActor
enum CockpitInboxReturn {
    private static var pending: (at: Date, task: Task<Void, Never>)?

    static func schedule(at date: Date?) {
        guard pending?.at != date else { return }
        pending?.task.cancel()
        pending = date.map { date in
            (date, Task { @MainActor in
                try? await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow) + 0.01))
                guard !Task.isCancelled else { return }
                pending = nil
                CockpitProjectionAreas.hub.invalidate(.inbox)
            })
        }
    }
}
