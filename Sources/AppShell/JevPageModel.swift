import CoreDomain
import Foundation

/// The one state switch on the Jev page. It maps onto `enabled` and `steeringEnabled` only; projects,
/// permitted actions, thresholds and the emergency stop stay exactly as they are.
enum JevRunState: CaseIterable, Hashable {
    case off, observing, steering

    init(_ settings: DecisionSettings) {
        if !settings.enabled {
            self = .off
        } else {
            self = settings.steeringEnabled ? .steering : .observing
        }
    }

    var title: String {
        switch self {
        case .off: String(localized: "Aus", bundle: .main)
        case .observing: String(localized: "Beobachten", bundle: .main)
        case .steering: String(localized: "Steuern", bundle: .main)
        }
    }

    func apply(to settings: inout DecisionSettings) {
        switch self {
        case .off:
            settings.enabled = false
        case .observing:
            settings.enabled = true
            settings.steeringEnabled = false
        case .steering:
            settings.enabled = true
            settings.steeringEnabled = true
        }
    }
}

/// How a verdict compares with what happened later.
enum JevComparison: Hashable {
    case agrees, differs, pending

    init(_ record: DecisionRecord) {
        guard let outcome = record.outcome else {
            self = .pending
            return
        }
        self = DecisionEvaluation.agrees(verdict: record.verdict, outcome: outcome, site: record.site)
            ? .agrees : .differs
    }
}

enum JevHistoryFilter: CaseIterable, Hashable {
    case all, differs, live, shadow, unchecked

    var title: String {
        switch self {
        case .all: String(localized: "Alle", bundle: .main)
        case .differs: String(localized: "Abweichungen", bundle: .main)
        case .live: String(localized: "Steuerurteile", bundle: .main)
        case .shadow: String(localized: "Schattenurteile", bundle: .main)
        case .unchecked: String(localized: "Ungeprüft", bundle: .main)
        }
    }

    func includes(_ record: DecisionRecord) -> Bool {
        switch self {
        case .all: true
        case .differs: JevComparison(record) == .differs
        case .live: record.mode == .live
        case .shadow: record.mode == .shadow
        case .unchecked: record.outcome == nil
        }
    }
}

/// What the Jev page shows, derived from the kept history without any model or network call.
@MainActor
struct JevPageModel {
    struct Day: Identifiable {
        let start: Date
        let records: [DecisionRecord]
        var id: Date {
            start
        }
    }

    static let historyWindow: TimeInterval = 7 * 24 * 3600
    static let attentionWindow: TimeInterval = 24 * 3600

    let records: [DecisionRecord]

    /// The last seven days, newest first.
    init(recent: [DecisionRecord], now: Date = Date()) {
        let since = now.addingTimeInterval(-Self.historyWindow)
        records = recent.filter { $0.at >= since }.sorted { $0.at > $1.at }
    }

    /// Verdicts of the last day that differ from what happened or acted on a session.
    func attention(now: Date = Date()) -> [DecisionRecord] {
        let since = now.addingTimeInterval(-Self.attentionWindow)
        return records.filter { $0.at >= since && ($0.mode == .live || JevComparison($0) == .differs) }
    }

    func history(filter: JevHistoryFilter, query: String) -> [DecisionRecord] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return records.filter { filter.includes($0) && (query.isEmpty || Self.matches($0, query: query)) }
    }

    static func matches(_ record: DecisionRecord, query: String) -> Bool {
        [
            record.project, record.excerpt, CockpitJev.siteTitle(record.site),
            CockpitJev.verdictTitle(record.verdict), record.verdict,
        ].contains { $0.localizedStandardContains(query) }
    }

    /// Newest day first; the order inside a day is kept.
    static func days(_ records: [DecisionRecord], calendar: Calendar = .current) -> [Day] {
        var order: [Date] = []
        var grouped: [Date: [DecisionRecord]] = [:]
        for record in records {
            let start = calendar.startOfDay(for: record.at)
            if grouped[start] == nil {
                order.append(start)
            }
            grouped[start, default: []].append(record)
        }
        return order.map { Day(start: $0, records: grouped[$0] ?? []) }
    }

    /// One line on what Jev does right now; the emergency stop always wins.
    static func headline(_ settings: DecisionSettings) -> String {
        if settings.emergencyStop {
            return String(localized: "Notaus aktiv · Jev fragt nichts ab", bundle: .main)
        }
        let projects = settings.projects.count
        switch JevRunState(settings) {
        case .off:
            return String(localized: "Jev ist aus · heutiges Verhalten gilt", bundle: .main)
        case _ where projects == 0 && !settings.allProjects:
            return String(localized: "Kein Projekt freigegeben", bundle: .main)
        case .observing:
            return String(localized: "Jev beobachtet \(projectsLabel(settings))", bundle: .main)
        case .steering where settings.liveSites.isEmpty:
            return String(localized: "Steuern · noch keine Aktion freigegeben", bundle: .main)
        case .steering:
            let actions = actionCount(settings.liveSites.count)
            return String(
                localized: "Jev steuert \(actions) in \(projectsLabel(settings, dative: true))",
                bundle: .main,
            )
        }
    }

    /// What switching to steering arms, named before it happens.
    static func armingSummary(_ settings: DecisionSettings) -> String {
        let sites = DecisionSite.allCases.filter(settings.liveSites.contains).map(CockpitJev.siteTitle)
        return String(
            localized: """
            Diese Aktionen wirken dann in \(projectsLabel(settings, dative: true)), sobald die Schwelle erreicht ist: \
            \(sites.joined(separator: ", ")).
            """,
            bundle: .main,
        )
    }

    /// "alle Projekte" once Jev covers every project, else the count of the chosen ones.
    static func projectsLabel(_ settings: DecisionSettings, dative: Bool = false) -> String {
        guard settings.allProjects else { return projectCount(settings.projects.count, dative: dative) }
        return dative ? String(localized: "allen Projekten", bundle: .main)
            : String(localized: "alle Projekte", bundle: .main)
    }

    static func projectCount(_ count: Int, dative: Bool = false) -> String {
        count == 1 ? String(localized: "1 Projekt", bundle: .main)
            : dative ? String(localized: "\(count) Projekten", bundle: .main)
            : String(localized: "\(count) Projekte", bundle: .main)
    }

    static func actionCount(_ count: Int) -> String {
        count == 1 ? String(localized: "1 Aktion", bundle: .main) : String(
            localized: "\(count) Aktionen",
            bundle: .main,
        )
    }

    static func permissionSummary(_ settings: DecisionSettings) -> String {
        let actions = actionCount(settings.liveSites.count)
        return String(localized: "\(projectsLabel(settings)) · \(actions) freigegeben", bundle: .main)
    }
}
