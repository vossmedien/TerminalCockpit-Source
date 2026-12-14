import CockpitInboxFeature
import Foundation
import ReleaseChannelFeature

/// Per-session native completion order, with immediate invalidation of superseded posts.
/// The ticket is not native question authority: Root's current-question predicate supplies that.
@MainActor
final class CockpitQuestionBannerQueue {
    private struct Entry {
        let id: UUID
        let task: Task<Void, Never>
    }

    private var entries: [String: Entry] = [:]

    @discardableResult
    func enqueue(
        _ identifier: String,
        _ work: @escaping @MainActor (_ isLatest: @escaping @MainActor () -> Bool) async -> Void,
    ) -> Task<Void, Never> {
        let previous = entries[identifier]?.task
        let id = UUID()
        let task = Task {
            await previous?.value
            await work { self.entries[identifier]?.id == id }
            if entries[identifier]?.id == id {
                entries[identifier] = nil
            }
        }
        entries[identifier] = Entry(id: id, task: task)
        return task
    }
}
