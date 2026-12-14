import CoreDomain
import Foundation

/// Starts the cockpit delegation for one board item and returns its binding. AppShell implements it
/// over the existing delegation path, which carries the issue reference as foreign key.
public protocol BoardDelegationStarting: Sendable {
    func startDelegation(for item: BoardItem) async throws -> BoardWorkBinding
}

public enum BoardStartRefusal: Error, Equatable, Sendable {
    case notReady(BoardColumn)
    case alreadyBound(BoardWorkBinding)
    /// Reopened issue without a filled "## Ursache" section (board plan §7.4); see `BoardReopenCause`.
    case causeMissing
    case briefingIncomplete([String])
    case openSubIssues(Int)
}

public struct BoardStartRule: Equatable, Sendable {
    public var columns: Set<BoardColumn>
    public var checksBriefing: Bool
    public var continuing: String?
    public var skipsOpenSubIssues: Bool
    public var releases: Set<String> = []
    public var keepsColumn = false

    public static let click = BoardStartRule(
        columns: [.bereit], checksBriefing: false, continuing: nil, skipsOpenSubIssues: true,
    )

    public static func lead(continuing: String? = nil) -> BoardStartRule {
        BoardStartRule(columns: [.briefing, .bereit], checksBriefing: true, continuing: continuing)
    }

    public static func acceptance(continuing: String? = nil, releases: Set<String> = []) -> BoardStartRule {
        var rule = BoardStartRule(columns: [.umgesetzt], checksBriefing: false, continuing: continuing)
        rule.releases = releases
        rule.keepsColumn = true
        return rule
    }

    public var isAcceptance: Bool {
        keepsColumn
    }

    /// The same rule, also releasing the binding of `delegationID`.
    public func releasing(_ delegationID: String) -> BoardStartRule {
        var rule = self
        rule.releases.insert(delegationID)
        return rule
    }

    public static let late = BoardStartRule(
        columns: [.briefing, .bereit, .inArbeit], checksBriefing: true, continuing: nil,
    )

    public init(
        columns: Set<BoardColumn>, checksBriefing: Bool, continuing: String?, skipsOpenSubIssues: Bool = false,
    ) {
        self.columns = columns
        self.checksBriefing = checksBriefing
        self.continuing = continuing
        self.skipsOpenSubIssues = skipsOpenSubIssues
    }

    /// Why `item` does not start under this rule, or nil. A binding refuses every start except the one
    /// continuing exactly that delegation; a continuation keeps any open column.
    public func refusal(for item: BoardItem, body: String?) -> BoardStartRefusal? {
        if let binding = item.binding {
            if releases.contains(binding.delegationID) {
                return [.umgesetzt, .inArbeit].contains(item.column) ? nil : .notReady(item.column)
            }
            guard continuing != nil, binding.delegationID == continuing else { return .alreadyBound(binding) }
            return item.column.isDone || item.column == .unbekannt ? .notReady(item.column) : nil
        }
        guard columns.contains(item.column) else { return .notReady(item.column) }
        if skipsOpenSubIssues, item.openSubIssues > 0 {
            return .openSubIssues(item.openSubIssues)
        }
        guard checksBriefing, item.column != .inArbeit else { return nil }
        let missing = BoardBriefing.missingSections(in: body)
        if !missing.isEmpty {
            return .briefingIncomplete(missing)
        }
        return item.isReopened && !BoardReopenCause.isFilled(in: body ?? "") ? .causeMissing : nil
    }
}

public struct BoardTicketRefusal: LocalizedError, Equatable, Sendable {
    public let text: String

    public init(_ text: String) {
        self.text = text
    }

    public var errorDescription: String? {
        text
    }
}
