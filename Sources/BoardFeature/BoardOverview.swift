import CoreDomain
import Foundation

/// Roles of the board plan (§3); `session` is any session without one of them.
public enum BoardSessionRole: String, CaseIterable, Sendable {
    case intake
    case lead
    case worker
    case reviewer
    case orchestrator
    case session
}

/// One board item as the overview shows it. The board adapter or its cache supplies it; `evidence`
/// comes from the same sources the status derivation reads, never from the overview itself.
public struct BoardOverviewEntry: Equatable, Sendable, Identifiable {
    public var item: BoardItem
    /// The project's display name; by default the repository's last path component.
    public var project: String
    public var evidence: BoardEvidence?
    /// When the board last changed the item; "Erledigt" counts only the last seven days by it.
    public var changedAt: Date?

    public init(item: BoardItem, project: String? = nil, evidence: BoardEvidence? = nil, changedAt: Date? = nil) {
        self.item = item
        self.project = project ?? Self.projectName(item.reference.repository)
        self.evidence = evidence
        self.changedAt = changedAt
    }

    public var id: BoardIssueReference {
        item.reference
    }

    /// Text badges of a compact card; status never rests on colour alone.
    public var badges: [BoardCardBadge] {
        var badges: [BoardCardBadge] = []
        if BoardOverview.userColumns.contains(item.column) {
            badges.append(.user)
        }
        if item.labels.contains(BoardOverview.coreRiskLabel) {
            badges.append(.coreRisk)
        }
        if item.reviewRound > 0 {
            badges.append(.reviewRound(item.reviewRound))
        }
        if item.isReopened {
            badges.append(.reopened)
        }
        return badges
    }

    /// Required review stages from the `pruefung:*` labels, without their prefix.
    public var requiredStages: [String] {
        item.labels.filter { $0.hasPrefix(BoardOverview.stageLabelPrefix) }
            .map { String($0.dropFirst(BoardOverview.stageLabelPrefix.count)) }.sorted()
    }

    static func projectName(_ repository: String) -> String {
        repository.split(separator: "/").last.map(String.init) ?? repository
    }
}

public enum BoardCardBadge: Equatable, Sendable {
    /// Waits for the user ("du").
    case user
    /// `risiko:kern`: E2E plus a boundary review; the full suite runs once per work package ("kern").
    case coreRisk
    /// Current review round of at most two ("Prüfung 1/2").
    case reviewRound(Int)
    case reopened
}

/// One open column of a lane.
public struct BoardLaneColumn: Equatable, Sendable, Identifiable {
    public var column: BoardColumn
    public var entries: [BoardOverviewEntry]

    public var id: String {
        column.rawValue
    }
}

/// One project's lane: the open columns of §4.2 in board order; "Erledigt" stays collapsed and holds
/// only what was done in the last seven days.
public struct BoardLane: Equatable, Sendable, Identifiable {
    public var project: String
    /// The repository (`owner/name`) of the lane's items; the WIP setting is keyed by it.
    public var repository: String
    public var columns: [BoardLaneColumn]
    public var recentlyDone: [BoardOverviewEntry]

    public var id: String {
        project
    }

    /// Items that take a WIP slot (`BoardWIPLimits.counts`): the lane's WIP (board plan §9.4, TC#277).
    public var inProgress: Int {
        inProgress(idle: [])
    }

    /// The same with the delegations the board slot found without an active worker (TC#282).
    public func inProgress(idle: Set<String>) -> Int {
        columns.reduce(0) { $0 + $1.entries.count { BoardWIPLimits.counts($0.item, idle: idle) } }
    }

    public var openCount: Int {
        columns.reduce(0) { $0 + $1.entries.count }
    }
}

/// Pure grouping of board items for the overview (board plan §10.1).
public enum BoardOverview {
    public static let recentWindow: TimeInterval = 7 * 24 * 60 * 60
    /// The open columns of §4.2 plus "Umgesetzt" (open until its journey) and "Unbekannt" (TC#216); the
    /// done columns ("Abgenommen", "Erledigt") are shown only as a count.
    public static let laneColumns: [BoardColumn] = BoardColumn.allCases.filter { !$0.isDone }
    /// Columns that wait for the user; they lead the overview.
    public static let userColumns: [BoardColumn] = [.wartetAufDich, .bittePruefen]
    static let coreRiskLabel = "risiko:kern"
    static let stageLabelPrefix = "pruefung:"

    /// Lanes of active projects: those with open items or something done in the last seven days.
    /// Most open items first, then by name.
    public static func lanes(_ entries: [BoardOverviewEntry], now: Date) -> [BoardLane] {
        Dictionary(grouping: entries, by: \.project)
            .map { project, items in lane(project: project, items: items, now: now) }
            .filter { $0.openCount > 0 || !$0.recentlyDone.isEmpty }
            .sorted { first, second in
                if first.openCount != second.openCount {
                    return first.openCount > second.openCount
                }
                return first.project.localizedStandardCompare(second.project) == .orderedAscending
            }
    }

    /// Board items that wait for the user: "Wartet auf dich" before "Bitte prüfen".
    public static func waitingForUser(_ entries: [BoardOverviewEntry]) -> [BoardOverviewEntry] {
        userColumns.flatMap { column in sorted(entries.filter { $0.item.column == column }) }
    }

    static func lane(project: String, items: [BoardOverviewEntry], now: Date) -> BoardLane {
        let columns = laneColumns.map { column in
            BoardLaneColumn(column: column, entries: sorted(items.filter { $0.item.column == column }))
        }
        let done = items.filter { entry in
            entry.item.column.isDone
                && entry.changedAt.map { now.timeIntervalSince($0) <= recentWindow } == true
        }
        let repository = sorted(items).first?.item.reference.repository ?? project
        return BoardLane(project: project, repository: repository, columns: columns, recentlyDone: sorted(done))
    }

    static func sorted(_ entries: [BoardOverviewEntry]) -> [BoardOverviewEntry] {
        entries.sorted { first, second in
            if first.item.reference.repository != second.item.reference.repository {
                return first.item.reference.repository < second.item.reference.repository
            }
            return first.item.reference.number < second.item.reference.number
        }
    }
}
