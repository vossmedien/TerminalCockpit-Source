import CockpitInboxFeature
import CodexAPI
import CompanionAPI
import CoreDomain
import Foundation
import ReleaseChannelFeature

/// Bounded native history for Codex sessions outside orchestration. Reads run in the background,
/// so a slow account cannot hold up companion commands or question publication.
@MainActor
final class CockpitCompanionHistory {
    struct Reference: Equatable, Sendable {
        let sessionID: SessionID
        let accountID: AccountID
        let threadID: String
        var historyAccountID: AccountID?

        var key: Key {
            Key(accountID: accountID, threadID: threadID, historyAccountID: historyAccountID ?? accountID)
        }
    }

    struct Key: Hashable, Sendable {
        let accountID: AccountID
        let threadID: String
        let historyAccountID: AccountID
    }

    private struct Entry {
        var messages: [CompanionSessionSnapshot.Message] = []
        var attemptedAt = Date.distantPast
        var generation = UUID()
        var task: Task<Void, Never>?
    }

    typealias Reader = @Sendable (Reference) async throws -> [CodexVisibleMessage]
    static let maximumConcurrentReads = 8
    static let shared = CockpitCompanionHistory()
    private var selected: [SessionID: Reference] = [:]
    private var entries: [Key: Entry] = [:]
    /// Bumped when `messages(for:)` may answer differently. Not observable: readers that memoise
    /// (the canvas history, `CockpitCanvasHistory`) name it in their key.
    private(set) var revision = 0

    func refresh(_ references: [Reference], now: Date = Date(), read: @escaping Reader) {
        let next = Dictionary(references.map { ($0.sessionID, $0) }) { first, _ in first }
        let retained = Set(next.values.map(\.key))
        for key in entries.keys where !retained.contains(key) {
            entries.removeValue(forKey: key)?.task?.cancel()
        }
        if selected != next {
            selected = next
            revision &+= 1
        }
        let availableSlots = Self.maximumConcurrentReads - entries.values.lazy.filter { $0.task != nil }.count
        guard availableSlots > 0 else { return }
        var queued: [(reference: Reference, attemptedAt: Date, position: Int)] = []
        var scheduledKeys: Set<Key> = []
        for (position, reference) in references.enumerated()
            where next[reference.sessionID] == reference && scheduledKeys.insert(reference.key).inserted {
            let entry = entries[reference.key] ?? Entry()
            guard entry.task == nil, now.timeIntervalSince(entry.attemptedAt) >= 15 else { continue }
            queued.append((reference, entry.attemptedAt, position))
        }
        for candidate in queued.sorted(by: {
            $0.attemptedAt == $1.attemptedAt ? $0.position < $1.position : $0.attemptedAt < $1.attemptedAt
        }).prefix(availableSlots) {
            startRead(candidate.reference, now: now, read: read)
        }
    }

    func messages(for reference: Reference) -> [CompanionSessionSnapshot.Message] {
        guard selected[reference.sessionID] == reference else { return [] }
        return entries[reference.key]?.messages ?? []
    }

    private func startRead(_ reference: Reference, now: Date, read: @escaping Reader) {
        let key = reference.key
        var entry = entries[key] ?? Entry()
        guard entry.task == nil, now.timeIntervalSince(entry.attemptedAt) >= 15 else { return }
        let generation = UUID()
        entry.attemptedAt = now
        entry.generation = generation
        let previous = entry.messages
        // The reader uses only account/thread; the initiating alias may leave while others remain.
        // Native history can contain long replies for hundreds of sessions. Convert and merge
        // away from the main actor so a batch of completed reads cannot stall the session grid.
        entry.task = Task.detached(priority: .utility) { [weak self] in
            let history = try? await read(reference)
            guard !Task.isCancelled else { return }
            let messages = history.map {
                CompanionMessageHistory.merge(previous, incoming: Self.messages($0, at: now))
            }
            await self?.finish(messages, key: key, generation: generation)
        }
        entries[key] = entry
    }

    private func finish(
        _ messages: [CompanionSessionSnapshot.Message]?, key: Key, generation: UUID,
    ) {
        // A cancelled native request can still arrive after the last alias leaves and this key is reused.
        guard var entry = entries[key], entry.generation == generation,
              selected.values.contains(where: { $0.key == key }) else { return }
        if let messages, messages != entry.messages {
            entry.messages = messages
            revision &+= 1
        }
        entry.task = nil
        entries[key] = entry
    }

    /// Keep long replies readable within the existing per-message and total payload limits.
    /// Only native assistant text is mirrored; terminal output, tools and instructions are excluded.
    nonisolated static func messages(
        _ history: [CodexVisibleMessage], at date: Date,
    ) -> [CompanionSessionSnapshot.Message] {
        var messages: [CompanionSessionSnapshot.Message] = []
        for message in history where message.role == .assistant
            && !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let text = message.text
            var start = text.startIndex
            var segment = 0
            while start < text.endIndex {
                let end = text.index(
                    start,
                    offsetBy: CompanionSessionSnapshot.maximumMessageLength,
                    limitedBy: text.endIndex,
                ) ?? text.endIndex
                messages.append(.init(
                    at: date, text: String(text[start ..< end]),
                    id: message.id.map { "\($0)|part:\(segment)" }, isObservedTime: true,
                ))
                start = end
                segment += 1
            }
        }
        return Array(messages.suffix(CompanionSessionSnapshot.maximumMessages))
    }
}
