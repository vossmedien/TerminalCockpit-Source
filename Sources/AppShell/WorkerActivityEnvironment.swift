import CockpitInboxFeature
import CoreDomain
import ReleaseChannelFeature
import SessionInsightFeature
import SwiftUI

/// The activity every chip and list shows, and where a click on it goes.
struct WorkerActivityContext: Equatable {
    /// Proves equal entries and project names by identity for value-backed test fixtures.
    final class Listing {
        let entries: [WorkerActivity.Entry]
        let projectNames: [ProjectID: String]

        init(entries: [WorkerActivity.Entry], projectNames: [ProjectID: String]) {
            self.entries = entries
            self.projectNames = projectNames
        }

        static func reusing(
            _ previous: Listing?, entries: [WorkerActivity.Entry], projectNames: [ProjectID: String],
        ) -> Listing {
            if let previous, previous.entries == entries, previous.projectNames == projectNames {
                return previous
            }
            return Listing(entries: entries, projectNames: projectNames)
        }
    }

    private let lookup: WorkerActivityLookup?
    let entries: [WorkerActivity.Entry]
    let projectNames: [ProjectID: String]
    private let listing: Listing?
    private let storedOpenSession: (SessionID) -> Void
    private let storedOpenItem: (SessionID, SessionBackgroundWork.Item) -> Void
    private let storedOpenOverview: () -> Void
    private let storedOpenAgents: () -> Void
    private let storedReservedTrailingWidth: CGFloat

    init(
        entries: [WorkerActivity.Entry] = [], projectNames: [ProjectID: String] = [:],
        openSession: @escaping (SessionID) -> Void = { _ in },
        openItem: @escaping (SessionID, SessionBackgroundWork.Item) -> Void = { _, _ in },
        openOverview: @escaping () -> Void = {}, openAgents: @escaping () -> Void = {},
        reservedTrailingWidth: CGFloat = 0,
    ) {
        self.init(
            lookup: nil, listing: nil, entries: entries, projectNames: projectNames, openSession: openSession,
            openItem: openItem, openOverview: openOverview, openAgents: openAgents,
            reservedTrailingWidth: reservedTrailingWidth,
        )
    }

    init(
        listing: Listing, openSession: @escaping (SessionID) -> Void,
        openItem: @escaping (SessionID, SessionBackgroundWork.Item) -> Void,
        openOverview: @escaping () -> Void, openAgents: @escaping () -> Void, reservedTrailingWidth: CGFloat,
    ) {
        self.init(
            lookup: nil, listing: listing, entries: listing.entries, projectNames: listing.projectNames,
            openSession: openSession, openItem: openItem, openOverview: openOverview, openAgents: openAgents,
            reservedTrailingWidth: reservedTrailingWidth,
        )
    }

    init(lookup: WorkerActivityLookup) {
        self.init(
            lookup: lookup, listing: nil, entries: [], projectNames: [:],
            openSession: { _ in }, openItem: { _, _ in }, openOverview: {}, openAgents: {},
            reservedTrailingWidth: 0,
        )
    }

    private init(
        lookup: WorkerActivityLookup?, listing: Listing?, entries: [WorkerActivity.Entry],
        projectNames: [ProjectID: String], openSession: @escaping (SessionID) -> Void,
        openItem: @escaping (SessionID, SessionBackgroundWork.Item) -> Void,
        openOverview: @escaping () -> Void, openAgents: @escaping () -> Void, reservedTrailingWidth: CGFloat,
    ) {
        self.lookup = lookup
        self.listing = listing
        self.entries = entries
        self.projectNames = projectNames
        storedOpenSession = openSession
        storedOpenItem = openItem
        storedOpenOverview = openOverview
        storedOpenAgents = openAgents
        storedReservedTrailingWidth = reservedTrailingWidth
    }

    @MainActor var allEntries: [WorkerActivity.Entry] {
        lookup?.allEntries ?? entries
    }

    @MainActor var reservedTrailingWidth: CGFloat {
        lookup?.reservedTrailingWidth ?? storedReservedTrailingWidth
    }

    @MainActor func entries(for scope: WorkerActivity.Scope) -> [WorkerActivity.Entry] {
        lookup?.entries(for: scope) ?? WorkerActivity.filtered(entries, scope: scope)
    }

    @MainActor func entries(forSession id: SessionID) -> [WorkerActivity.Entry] {
        lookup?.entries(forSession: id) ?? WorkerActivity.filtered(entries, scope: .session(id))
    }

    @MainActor func entries(forProject id: ProjectID) -> [WorkerActivity.Entry] {
        lookup?.entries(forProject: id) ?? WorkerActivity.filtered(entries, scope: .project(id))
    }

    @MainActor func projectName(for id: ProjectID) -> String? {
        lookup?.projectNames[id] ?? projectNames[id]
    }

    @MainActor func parentID(forWorkerIDs ids: Set<SessionID>) -> SessionID? {
        if let lookup {
            return lookup.parentID(forWorkerIDs: ids)
        }
        return entries.first { $0.kind == .worker && ids.contains($0.sessionID) }?.parentID
    }

    @MainActor func openSession(_ id: SessionID) {
        (lookup?.openSession ?? storedOpenSession)(id)
    }

    @MainActor func openItem(_ sessionID: SessionID, _ item: SessionBackgroundWork.Item) {
        (lookup?.openItem ?? storedOpenItem)(sessionID, item)
    }

    @MainActor func openOverview() {
        (lookup?.openOverview ?? storedOpenOverview)()
    }

    @MainActor func openAgents() {
        (lookup?.openAgents ?? storedOpenAgents)()
    }

    @MainActor func open(_ entry: WorkerActivity.Entry) {
        if let item = entry.item {
            openItem(entry.sessionID, item)
        } else {
            openSession(entry.sessionID)
        }
    }

    /// The cards are 380 pt wide with 16 pt to the edge; the list keeps another 16 pt gap to them.
    static func reservedWidth(visibleQuestionCards: Int) -> CGFloat {
        visibleQuestionCards > 0 ? 380 + 16 + 16 : 0
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        if lhs.lookup != nil || rhs.lookup != nil {
            return lhs.lookup === rhs.lookup
        }
        guard lhs.storedReservedTrailingWidth == rhs.storedReservedTrailingWidth else { return false }
        if let left = lhs.listing, let right = rhs.listing {
            return left === right
        }
        return lhs.entries == rhs.entries && lhs.projectNames == rhs.projectNames
    }
}

extension EnvironmentValues {
    @Entry var workerActivity = WorkerActivityContext()
}

extension WorkerActivity.Status {
    var title: String {
        switch self {
        case .waiting: String(localized: "wartet auf dich", bundle: .main)
        case .blocked: String(localized: "blockiert", bundle: .main)
        case .running: String(localized: "läuft", bundle: .main)
        case .idle: String(localized: "bereit", bundle: .main)
        case .done: String(localized: "fertig", bundle: .main)
        case .ended: String(localized: "beendet ohne Ergebnis", bundle: .main)
        case .unknown: String(localized: "Status unbekannt", bundle: .main)
        }
    }

    var color: Color {
        switch self {
        case .waiting: .orange
        case .blocked: .red
        case .running: .green
        case .idle: .secondary
        case .done: .blue
        case .ended, .unknown: .gray
        }
    }
}

extension WorkerActivity.Kind {
    var title: String {
        switch self {
        case .worker: String(localized: "Worker", bundle: .main)
        case .process: String(localized: "Prozesse", bundle: .main)
        case .subagent: String(localized: "Subagenten", bundle: .main)
        }
    }

    var symbol: String {
        switch self {
        case .worker: "point.3.connected.trianglepath.dotted"
        case .process: "terminal"
        case .subagent: "arrow.triangle.branch"
        }
    }
}
