import Foundation

/// One release candidate as the history sees it. `ReleaseChannelFeature` owns the channel; an AppShell
/// adapter maps its candidates to this record, so this module does not depend on the channel.
public struct ActivityTimelineReleaseRecord: Equatable, Sendable {
    public enum Phase: String, Sendable {
        /// Assembling, frozen, building or built: not delivered yet.
        case open
        case delivered
        case rejected
    }

    public var id: String
    public var label: String
    public var project: String
    public var projectID: String?
    /// The last change: delivery for a delivered candidate, otherwise its latest phase change.
    public var at: Date
    public var phase: Phase
    /// The queued branches it contains; they join the candidate to the delegations that produced them.
    public var branches: [String]
    public var reason: String?

    public init(
        id: String, label: String, project: String, at: Date, phase: Phase, branches: [String],
        projectID: String? = nil, reason: String? = nil,
    ) {
        self.id = id
        self.label = label
        self.project = project
        self.at = at
        self.phase = phase
        self.branches = branches
        self.projectID = projectID
        self.reason = reason
    }
}

/// Port for the release history; implemented in AppShell over the release channel store, read off the
/// main thread. `since` bounds the read; `nil` reads what the channel retains.
public protocol ActivityTimelineReleaseHistoryReading: Sendable {
    func releases(since: Date?) async throws -> [ActivityTimelineReleaseRecord]
}

public extension ActivityTimelineEvent {
    init(release record: ActivityTimelineReleaseRecord) {
        let result: ActivityTimelineResult = switch record.phase {
        case .open: .pending
        case .delivered: .delivered
        case .rejected: .rejected
        }
        self.init(
            id: "release|" + record.id, at: record.at, kind: .release, project: record.project,
            title: record.label, projectID: record.projectID,
            references: Set(record.branches.map(Self.branchReference)), detail: record.reason, result: result,
        )
    }
}
