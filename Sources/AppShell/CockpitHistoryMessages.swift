import CodexAPI
import CryptoKit
import Foundation
import Observation

/// Native messages keep their real role. A read time is explicitly a first-observed time.
@MainActor
@Observable
final class CockpitHistoryMessages {
    private(set) var items: [CockpitSessionHistoryItem] = []
    private(set) var capturedBindings = Set<String>()
    private(set) var isRefreshing = false
    @ObservationIgnored private var refreshWaiters: [CheckedContinuation<Void, Never>] = []

    func beginRefresh() -> Bool {
        guard !isRefreshing else { return false }
        isRefreshing = true
        return true
    }

    func beginRefreshWhenAvailable() async -> Bool {
        if isRefreshing {
            await withCheckedContinuation { refreshWaiters.append($0) }
        }
        return !Task.isCancelled && beginRefresh()
    }

    func finishRefresh() {
        isRefreshing = false
        let waiters = refreshWaiters
        refreshWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func capture(_ source: CockpitHistorySummarySnapshot.CapturedSource) {
        guard source.availability == .captured else { return }
        capturedBindings.insert(source.source.referenceKey)
        var retained = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var occurrences: [String: Int] = [:]
        for message in source.messages where !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let digest = SHA256.hash(data: Data((message.role.rawValue + "|" + message.text).utf8))
                .map { String(format: "%02x", $0) }.joined()
            let count = occurrences[digest, default: 0]
            occurrences[digest] = count + 1
            let identifier = message.id ?? "observed:\(digest):\(count)"
            let item = CockpitSessionHistoryItem(
                source: source.source, origin: .native(role: message.role, retainedID: identifier),
                time: .firstObserved(source.capturedAt), markdown: message.text,
            )
            if retained[item.id] == nil {
                retained[item.id] = item
            }
        }
        items = Array(retained.values.sorted { $0.time.date > $1.time.date }.prefix(1000))
    }
}
