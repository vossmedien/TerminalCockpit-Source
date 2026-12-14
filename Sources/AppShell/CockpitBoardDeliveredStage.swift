import BoardFeature
import CoreDomain
import Foundation

/// Aligns open board items between the `umgesetzt` label and `Umgesetzt` column once per housekeeping pass
/// (TC#250), capped at `CockpitBoardHousekeeping.itemsPerPass` so one slot never bursts writes. A label a hand
/// reset left behind is removed instead (TC#364, `CockpitBoardImplementedBook`).
enum CockpitBoardDeliveredStage {
    static func batch(
        _ items: [BoardItem], ledger: BoardImplementedLedger = .init(),
        limit: Int = CockpitBoardHousekeeping.itemsPerPass,
    ) -> [BoardItem] {
        Array(items.filter { BoardDeliveredStage.action(for: $0, ledger: ledger) != nil }.prefix(limit))
    }
}

extension CockpitRootView {
    func alignDeliveredBoardItems(
        items: [BoardItem], workflow: BoardWorkflow, book: CockpitBoardImplementedBook = .shared,
    ) async {
        let ledger = book.update { $0.observe(items) }
        for item in CockpitBoardDeliveredStage.batch(items, ledger: ledger) {
            do {
                let dropping = ledger.dropsLabel(item)
                let written = try await workflow.alignDelivered(item, ledger: ledger)
                if dropping {
                    book.update { $0.labelDropped(item.reference) }
                } else if let written, written.column == .umgesetzt {
                    book.update { $0.recordImplemented(written) }
                }
            } catch {
                CockpitOrchestrationLog.logger
                    .error("board delivered align failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

/// TC#364: the app's `BoardImplementedLedger` in `board-implemented.json`, so a hand reset out of "Umgesetzt"
/// holds across restarts. Writes are synchronous and small and happen only when the ledger changes. A test runner
/// keeps it in memory, as `CockpitBoardReviewClock` does.
final class CockpitBoardImplementedBook: @unchecked Sendable {
    static let shared = CockpitBoardImplementedBook(file: defaultFile())
    private let lock = NSLock()
    private let file: URL?
    private var ledger: BoardImplementedLedger?

    init(file: URL?) {
        self.file = file
    }

    static func defaultFile() -> URL? {
        CockpitBoardReviewClock.defaultFile()?.deletingLastPathComponent().appending(path: "board-implemented.json")
    }

    var current: BoardImplementedLedger {
        lock.withLock { loaded() }
    }

    /// Applies `change` and stores the ledger when it changed; returns the ledger after the change.
    @discardableResult
    func update(_ change: (inout BoardImplementedLedger) -> Void) -> BoardImplementedLedger {
        lock.withLock {
            let before = loaded()
            var next = before
            change(&next)
            if next != before {
                store(next)
            }
            return next
        }
    }

    private func loaded() -> BoardImplementedLedger {
        if let ledger {
            return ledger
        }
        let read = file.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(BoardImplementedLedger.self, from: $0) } ?? BoardImplementedLedger()
        ledger = read
        return read
    }

    private func store(_ next: BoardImplementedLedger) {
        ledger = next
        guard let file else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(next).write(to: file, options: .atomic)
        } catch {
            CockpitOrchestrationLog.logger.error("board implemented ledger not written: \(error, privacy: .public)")
        }
    }
}
