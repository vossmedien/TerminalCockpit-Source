import CodexAPI
import Foundation
import Observation

/// On-demand native history. Only a 100-message window is rendered, even during whole-history search.
@MainActor
@Observable
final class CockpitChatConversationHistory {
    private(set) var items: [CockpitSessionHistoryItem] = [] // newest first; older pages append in linear time
    private(set) var nextCursor: CodexVisibleHistoryCursor?
    private(set) var hasLoaded = false
    private(set) var isLoading = false
    private(set) var matches: [String] = []
    var position = 0
    var windowOffset = 0
    var query = "" {
        didSet { rebuildMatches() }
    }

    var notice: String?
    private var ids = Set<String>()
    private var cursors = Set<CodexVisibleHistoryCursor>()
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var searchGeneration = 0

    var isComplete: Bool {
        hasLoaded && nextCursor == nil
    }

    var selectedID: String? {
        matches.isEmpty ? nil : matches[min(position, matches.count - 1)]
    }

    var visible: [CockpitSessionHistoryItem] {
        let index = selectedID.flatMap { id in items.firstIndex { $0.id == id } }
        let start = index.map { max(0, $0 - 50) } ?? min(windowOffset, max(0, items.count - 100))
        return Array(items[start ..< min(items.count, start + 100)].reversed())
    }

    func move(_ direction: Int) {
        guard !matches.isEmpty else { return }
        position = (position - direction + matches.count) % matches.count
    }

    func reset() {
        guard !isLoading else { return }
        searchTask?.cancel(); searchTask = nil; searchGeneration += 1
        items = []; ids = []; cursors = []; matches = []
        position = 0; windowOffset = 0; nextCursor = nil; hasLoaded = false; notice = nil
    }

    func load(
        source: CockpitSessionHistoryItem.Source, all: Bool = false,
        read: (CodexVisibleHistoryCursor?) async throws -> CodexVisibleHistoryPage,
    ) async {
        guard !isLoading, !isComplete else { return }
        isLoading = true; notice = nil
        defer { isLoading = false }
        var pages = 0
        let previousCount = items.count
        do {
            repeat {
                try Task.checkCancellation()
                let page = try await read(nextCursor)
                try Task.checkCancellation()
                try append(page, source: source)
                pages += 1
            } while !isComplete && (all || (items.count - previousCount < 8 && pages < 8))
        } catch is CancellationError {
            // Already captured pages remain useful; cancellation never submits or resumes anything.
        } catch { notice = error.localizedDescription }
    }

    private func append(_ page: CodexVisibleHistoryPage, source: CockpitSessionHistoryItem.Source) throws {
        if let cursor = page.nextCursor, cursors.contains(cursor) {
            throw CodexVisibleHistoryError.invalidPagination
        }
        guard page.entries.allSatisfy({ $0.message.id?.isEmpty == false }) else {
            throw CodexVisibleHistoryError.invalidPagination
        }
        let observed = Date()
        var added: [CockpitSessionHistoryItem] = []
        var pageIDs = Set<String>()
        let expandedSnapshot = nextCursor?.reader == .claude
        for entry in page.entries.reversed() {
            guard let id = entry.message.id else { throw CodexVisibleHistoryError.invalidPagination }
            let item = CockpitSessionHistoryItem(
                source: source, origin: .native(role: entry.message.role, retainedID: id),
                time: entry.recordedAt.map(CockpitSessionHistoryItem.Time.native) ?? .firstObserved(observed),
                markdown: entry.message.text,
            )
            guard pageIDs.insert(item.id).inserted else { continue }
            let isNew = ids.insert(item.id).inserted
            if expandedSnapshot || isNew {
                added.append(item)
            }
        }
        merge(added, pageIDs: pageIDs, expandedSnapshot: expandedSnapshot)
        if let cursor = page.nextCursor {
            cursors.insert(cursor)
        }
        nextCursor = page.nextCursor
        hasLoaded = true
    }

    private func merge(_ added: [CockpitSessionHistoryItem], pageIDs: Set<String>, expandedSnapshot: Bool) {
        if expandedSnapshot {
            // Claude supplies an expanded tail snapshot, which can include newer messages as well.
            items = added + items.filter { !pageIDs.contains($0.id) }
        } else {
            items.append(contentsOf: added)
        }
        if expandedSnapshot || searchTask != nil {
            rebuildMatches()
        } else if !query.isEmpty {
            matches.append(contentsOf: added.filter { $0.markdown.localizedStandardContains(query) }.map(\.id))
        }
    }

    private func rebuildMatches() {
        searchTask?.cancel(); searchTask = nil; searchGeneration += 1
        position = 0; windowOffset = 0
        matches = []
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let captured = items, text = query, generation = searchGeneration
        searchTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            let worker = Task.detached(priority: .utility) {
                var result: [String] = []
                for item in captured {
                    if Task.isCancelled {
                        return result
                    }
                    if item.markdown.localizedStandardContains(text) {
                        result.append(item.id)
                    }
                }
                return result
            }
            let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, generation == searchGeneration else { return }
            matches = result; searchTask = nil
        }
    }
}
