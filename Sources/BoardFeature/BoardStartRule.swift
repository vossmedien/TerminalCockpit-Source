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
    /// A lead's bound start (TC#169) on a briefing without these required sections (AC-2, `BoardBriefing`).
    case briefingIncomplete([String])
    /// TC#318: parent issue still has open GitHub sub-issues (`subIssuesSummary`).
    case openSubIssues(Int)
}

/// Which items a start takes. The "Starten" click takes only `Bereit` (its briefing check stays in
/// AppShell); a lead's bound `cockpit_delegate` (TC#169) takes `Briefing` or `Bereit` with a complete
/// briefing, and `continuing` takes over the binding of the delegation it carries on. A late binding
/// (`late`, TC#202) also takes `In Arbeit` without binding, whose briefing is not checked again.
public struct BoardStartRule: Equatable, Sendable {
    public var columns: Set<BoardColumn>
    public var checksBriefing: Bool
    public var continuing: String?
    public var skipsOpenSubIssues: Bool
    /// TC#355: bindings of these delegations (accepted implementation orders) do not refuse an acceptance start.
    public var releases: Set<String> = []
    /// TC#355: an acceptance start binds without moving the item, so "Umgesetzt" stays and holds no WIP slot.
    public var keepsColumn = false

    public static let click = BoardStartRule(
        columns: [.bereit], checksBriefing: false, continuing: nil, skipsOpenSubIssues: true,
    )

    public static func lead(continuing: String? = nil) -> BoardStartRule {
        BoardStartRule(columns: [.briefing, .bereit], checksBriefing: true, continuing: continuing)
    }

    /// TC#355: an acceptance, journey or integration order (`execution_mode: acceptance`). It takes "Umgesetzt",
    /// whose implementation is done, and an item still bound to an accepted implementation order (`releases`,
    /// also while its sync has not moved it out of "In Arbeit"). A new implementation order keeps `lead`, where
    /// "Umgesetzt" stays closed.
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

    /// TC#202: a delegation that ran without a ticket binds one after the fact (`cockpit_lead_decision` with
    /// `ticket`). No worker starts; any binding refuses, the delegation's own one as `alreadyBound` too, so an
    /// item it already holds is not written again.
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

/// A refused bound start, in German for the requesting lead (TC#169).
public struct BoardTicketRefusal: LocalizedError, Equatable, Sendable {
    public let text: String

    public init(_ text: String) {
        self.text = text
    }

    public var errorDescription: String? {
        text
    }
}
