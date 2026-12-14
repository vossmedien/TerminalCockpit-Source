import CoreDomain
import Foundation

public enum BoardDeliveredStage {
    public enum Action: Equatable, Sendable {
        case moveToDelivered(from: BoardColumn)
        case addDeliveredLabel
        case dropDeliveredLabel(column: BoardColumn)
    }

    /// Columns where label `umgesetzt` never overwrites the board status.
    public static let keptColumns: Set<BoardColumn> = [
        .abgenommen,
        .erledigt,
        .wartetAufDich,
        .umgesetzt,
        .unbekannt,
    ]

    public static let beforeWorkColumns: Set<BoardColumn> = [.eingang, .zugeordnet, .briefing, .bereit]

    public static func action(for item: BoardItem, ledger: BoardImplementedLedger = .init()) -> Action? {
        if ledger.dropsLabel(item) || (item.isDelivered && beforeWorkColumns.contains(item.column)) {
            return .dropDeliveredLabel(column: item.column)
        }
        if item.isDelivered {
            guard !keptColumns.contains(item.column) else { return nil }
            return .moveToDelivered(from: item.column)
        }
        guard item.column == .umgesetzt else { return nil }
        return .addDeliveredLabel
    }

    public static func comment(movedFrom column: BoardColumn) -> String {
        "Label `\(BoardLabel.delivered)`: Status „\(column.rawValue)“ → „\(BoardColumn.umgesetzt.rawValue)“."
    }

    public static func droppedLabelComment(column: BoardColumn) -> String {
        "Status „\(column.rawValue)“ wurde von Hand zurückgesetzt: Label `\(BoardLabel.delivered)` entfernt, "
            + "die Spalte gilt."
    }

    public static func beforeWorkComment(column: BoardColumn) -> String {
        "Status „\(column.rawValue)“ liegt vor der Umsetzung: Label `\(BoardLabel.delivered)` entfernt, die Spalte "
            + "gilt (eine durchgefallene Journey setzt „\(BoardColumn.bereit.rawValue)“)."
    }

    public static func implementedComment(from column: BoardColumn, candidate: String?) -> String {
        "Abnahme und Integration auf Default-Branch belegt\(candidate.map { " (Kandidat \($0))" } ?? ""): "
            + "Status „\(column.rawValue)“ → „\(BoardColumn.umgesetzt.rawValue)“."
    }
}

public extension BoardWorkflow {
    /// Applies `BoardDeliveredStage.action(for:)` against `item.revision`. A stale revision throws
    /// without overwriting a concurrently moved column; the next board pass re-evaluates fresh state.
    @discardableResult
    func alignDelivered(_ item: BoardItem, ledger: BoardImplementedLedger = .init()) async throws -> BoardItem? {
        guard let action = BoardDeliveredStage.action(for: item, ledger: ledger) else { return nil }
        var updated = item
        switch action {
        case let .moveToDelivered(previous):
            updated.column = .umgesetzt
            let written = try await board.write(updated, expectedRevision: item.revision)
            try await board.comment(on: item.reference, text: BoardDeliveredStage.comment(movedFrom: previous))
            return written
        case .addDeliveredLabel:
            updated.labels.insert(BoardLabel.delivered)
            return try await board.write(updated, expectedRevision: item.revision)
        case let .dropDeliveredLabel(column):
            updated.labels = updated.labels.filter { !BoardLabel.isDelivered($0) }
            let written = try await board.write(updated, expectedRevision: item.revision)
            let text = BoardDeliveredStage.beforeWorkColumns.contains(column)
                ? BoardDeliveredStage.beforeWorkComment(column: column)
                : BoardDeliveredStage.droppedLabelComment(column: column)
            try? await board.comment(on: item.reference, text: text)
            return written
        }
    }

    @discardableResult
    func markImplemented(_ item: BoardItem, candidate: String? = nil) async throws -> BoardItem? {
        guard [.inArbeit, .abnahme].contains(item.column) else { return nil }
        let previous = item.column
        var updated = item
        updated.column = .umgesetzt
        updated.labels.insert(BoardLabel.delivered)
        updated.candidate = candidate ?? item.candidate
        let written = try await board.write(updated, expectedRevision: item.revision)
        try? await board.comment(
            on: item.reference,
            text: BoardDeliveredStage.implementedComment(from: previous, candidate: updated.candidate),
        )
        return written
    }
}
