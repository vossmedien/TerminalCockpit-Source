import Foundation

public protocol LeitstandLedgerStore: Sendable {
    func load() -> Data?
    func save(_ data: Data)
}

/// Exactly-once bookkeeping by command id (ADR 0064 point 6). An entry is persisted as started
/// before the handler runs and replaced by the result afterwards. One object per file: two ledgers
/// over the same store would overwrite each other's entries.
@MainActor
public final class LeitstandCommandLedger {
    public enum Decision: Sendable, Equatable {
        case run
        /// Finished before, or started by an earlier process run: answer with this, do not run.
        case resend(LeitstandCommandResult)
        /// Running in this process; its result follows by itself.
        case ignore
    }

    public static let retention: TimeInterval = 24 * 3600
    /// Beyond it the oldest finished entries go: the file is rewritten on every command.
    public static let maximumEntries = 500
    public nonisolated static let unclearResult = LeitstandCommandResult.failed(
        "unclear_whether_ran", "Unklar, ob der Befehl vor einem Neustart der App ausgeführt wurde.",
    )

    private struct Entry: Codable, Sendable {
        var startedAt: Date
        var result: LeitstandCommandResult?
    }

    private let store: any LeitstandLedgerStore
    private let now: @Sendable () -> Date
    private var entries: [String: Entry]
    private var running: Set<String> = []

    public init(store: any LeitstandLedgerStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.now = now
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        entries = store.load().flatMap { try? decoder.decode([String: Entry].self, from: $0) } ?? [:]
    }

    public func begin(id: String) -> Decision {
        prune()
        if let entry = entries[id] {
            if let result = entry.result {
                return .resend(result)
            }
            if running.contains(id) {
                return .ignore
            }
            entries[id]?.result = Self.unclearResult
            persist()
            return .resend(Self.unclearResult)
        }
        entries[id] = Entry(startedAt: now(), result: nil)
        running.insert(id)
        persist()
        return .run
    }

    public func finish(id: String, result: LeitstandCommandResult) {
        running.remove(id)
        entries[id] = Entry(startedAt: entries[id]?.startedAt ?? now(), result: result)
        persist()
    }

    private func prune() {
        let cutoff = now().addingTimeInterval(-Self.retention)
        entries = entries.filter { $0.value.startedAt >= cutoff || running.contains($0.key) }
        let surplus = entries.count - (Self.maximumEntries - 1)
        guard surplus > 0 else { return }
        let oldest = entries.filter { !running.contains($0.key) }.sorted { $0.value.startedAt < $1.value.startedAt }
        for (id, _) in oldest.prefix(surplus) {
            entries[id] = nil
        }
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(entries) {
            store.save(data)
        }
    }
}
