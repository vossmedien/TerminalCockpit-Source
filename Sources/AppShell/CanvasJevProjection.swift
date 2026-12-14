import CockpitInboxFeature
import CoreDomain
import Foundation
import Synchronization

/// A captured decision-instance state, supplied by composition without consulting Jev.
struct CanvasJevInput: Sendable {
    let settings: DecisionSettings
    let projects: Set<String>
    let isConfigured: Bool
    let hasKey: Bool?
    let failure: String?
    let hasLoadedHistory: Bool
    let records: [DecisionRecord]
    let observedAt: Date
    var keyRejected = false
}

/// The last projection and what it was made from: the board projects Jev with every change of any
/// session, mostly over the same records (sample of build 1910: `project` ~100 main-thread samples,
/// most of them copying records in `recent`).
final class CanvasJevProjectionCache: Sendable {
    static let shared = CanvasJevProjectionCache()

    private struct Last {
        let input: CanvasJevInput
        let projection: CanvasJevProjection
        /// Every record was at or before the capture time, so a later capture over the same records
        /// shows the same decisions.
        let covered: Bool
    }

    private let last = Mutex<Last?>(nil)
    private let computed = Mutex(0)

    /// Projections computed rather than served; tests read it.
    var computations: Int {
        computed.withLock { $0 }
    }

    /// Served from the last projection when only the capture time moved on and every record was
    /// already within it.
    func project(_ input: CanvasJevInput) -> CanvasJevProjection {
        if let hit = last.withLock({ $0 }), hit.covered, hit.input.projectsLike(input) {
            return hit.projection.captured(at: input.observedAt)
        }
        let projection = CanvasJevProjection.projecting(input)
        let covered = input.records.allSatisfy { $0.at <= input.observedAt }
        last.withLock { $0 = Last(input: input, projection: projection, covered: covered) }
        computed.withLock { $0 += 1 }
        return projection
    }
}

extension CanvasJevInput {
    /// Equal state captured at the same time or later. The records compare by buffer identity first:
    /// an unchanged history costs no element comparison.
    func projectsLike(_ later: Self) -> Bool {
        later.observedAt >= observedAt && settings == later.settings && projects == later.projects
            && isConfigured == later.isConfigured && hasKey == later.hasKey && failure == later.failure
            && hasLoadedHistory == later.hasLoadedHistory && keyRejected == later.keyRejected
            && records == later.records
    }
}

/// Jev is an in-process decision instance, independent of native sessions and workers.
struct CanvasJevProjection: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case off, shadow, live, emergency
    }

    /// Configuration and the last reported failure are not a live reachability probe.
    enum Availability: Equatable, Sendable {
        case unconfigured, credentialUnknown, credentialMissing, credentialRejected, configured, failed

        var isWarning: Bool {
            self == .failed || self == .credentialRejected
        }
    }

    enum HistoryCoverage: Equatable, Sendable {
        case notLoaded, retainedHistory
    }

    struct Project: Equatable, Sendable {
        /// DecisionSettings gates projects by exact title, not by native project ID.
        let title: String
        let configuredMode: Mode
        let sites: [DecisionSite: DecisionMode]
    }

    struct Decision: Equatable, Identifiable, Sendable {
        enum Comparison: Equatable, Sendable {
            case pending, agrees, differs
        }

        let id: UUID
        let at: Date
        let project: String
        let site: DecisionSite
        let model: String
        let verdict: String
        let mode: DecisionMode
        /// Ground truth recorded later; neither a live verdict nor agreement proves causation.
        let outcome: String?
        let outcomeAt: Date?
        let comparison: Comparison

        init(_ record: DecisionRecord) {
            id = record.id
            at = record.at
            project = record.project
            site = record.site
            model = record.model
            verdict = record.verdict
            mode = record.mode
            outcome = record.outcome
            outcomeAt = record.outcomeAt
            comparison = record.outcome.map {
                DecisionEvaluation.agrees(verdict: record.verdict, outcome: $0, site: record.site)
                    ? .agrees : .differs
            } ?? .pending
        }
    }

    static let entityID = "jev"
    static let recentDecisionLimit = 3

    let configuredMode: Mode
    let availability: Availability
    let failure: String?
    let projects: [Project]
    let historyCoverage: HistoryCoverage
    let recentDecisions: [Decision]
    /// Capture time, never substituted for a decision or outcome timestamp.
    let observedAt: Date

    /// The same projection as captured at `date`.
    func captured(at date: Date) -> Self {
        Self(
            configuredMode: configuredMode, availability: availability, failure: failure, projects: projects,
            historyCoverage: historyCoverage, recentDecisions: recentDecisions, observedAt: date,
        )
    }

    /// The same projection as `projecting(input)`, served from `CanvasJevProjectionCache.shared`.
    static func project(_ input: CanvasJevInput) -> Self {
        CanvasJevProjectionCache.shared.project(input)
    }

    static func projecting(_ input: CanvasJevInput) -> Self {
        let projects = input.projects.union(input.settings.projects).sorted().map { title in
            let sites = Dictionary(uniqueKeysWithValues: DecisionSite.allCases.map {
                ($0, input.settings.mode(for: $0, project: title))
            })
            return Project(
                title: title, configuredMode: mode(input.settings, sites: Array(sites.values)), sites: sites,
            )
        }
        return Self(
            configuredMode: mode(input.settings, sites: projects.flatMap(\.sites.values)),
            availability: availability(input), failure: input.failure, projects: projects,
            historyCoverage: input.hasLoadedHistory ? .retainedHistory : .notLoaded,
            recentDecisions: recent(input.records, observedAt: input.observedAt), observedAt: input.observedAt,
        )
    }

    /// Keep only the three displayed records while scanning, rather than sorting the whole history.
    private static func recent(_ records: [DecisionRecord], observedAt: Date) -> [Decision] {
        var newest: [DecisionRecord] = []
        for record in records where record.at <= observedAt {
            let index = newest.firstIndex {
                record.at == $0.at ? record.id.uuidString < $0.id.uuidString : record.at > $0.at
            } ?? newest.endIndex
            guard index < recentDecisionLimit else { continue }
            newest.insert(record, at: index)
            if newest.count > recentDecisionLimit {
                newest.removeLast()
            }
        }
        return newest.map(Decision.init)
    }

    private static func mode(_ settings: DecisionSettings, sites: [DecisionMode]) -> Mode {
        if settings.emergencyStop {
            return .emergency
        }
        if sites.contains(.live) {
            return .live
        }
        return sites.contains(.shadow) ? .shadow : .off
    }

    private static func availability(_ input: CanvasJevInput) -> Availability {
        if input.failure != nil {
            if input.keyRejected {
                return .credentialRejected
            }
            return input.hasKey == false ? .credentialMissing : .failed
        }
        if input.hasKey == false {
            return .credentialMissing
        }
        guard input.isConfigured else { return .unconfigured }
        return input.hasKey == true ? .configured : .credentialUnknown
    }
}
