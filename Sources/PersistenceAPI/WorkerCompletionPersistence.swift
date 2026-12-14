import CoreDomain
import Foundation

/// One finished worker, recorded when its tile closes (user decision 26.10.2026: completions must stay
/// traceable independently of any open session). Accounts are named, never credentials.
public struct WorkerCompletionRecord: Codable, Equatable, Identifiable, Sendable {
    public enum Result: String, Codable, CaseIterable, Sendable {
        case success = "erfolg"
        /// The worker reported a failure or a timeout: part of the work may be done.
        case partial = "teilweise"
        case aborted = "abbruch"

        public init(_ outcome: DelegationOutcome?) {
            switch outcome ?? .success {
            case .success: self = .success
            case .failure, .timeout: self = .partial
            case .cancelled: self = .aborted
            }
        }
    }

    /// The delegation ID: one record per delegation, a later close of the same worker replaces it.
    public let id: String
    public var projectID: ProjectID?
    public var project: String
    public var title: String
    public var goal: String?
    public var result: Result
    /// The lead's or the integration's verdict, e.g. "abgenommen" or "Änderungen verlangt".
    public var acceptance: String?
    public var summary: String
    public var nextStep: String?
    public var branch: String?
    public var revision: String?
    public var evidence: [String]
    public var provider: String?
    public var model: String?
    public var effort: String?
    public var account: String?
    public var sessionID: SessionID?
    public var threadID: String?
    public var workingDirectory: String?
    /// `lead-worker` or `external-worker`.
    public var origin: String
    public var startedAt: Date?
    /// When the worker reported; the list is ordered by it.
    public var endedAt: Date
    public var closedAt: Date
    public var closeReason: String

    public var delegationID: String {
        id
    }

    public init(
        id: String, project: String, title: String, result: Result, summary: String, origin: String,
        endedAt: Date, closedAt: Date, closeReason: String,
    ) {
        self.id = id
        self.project = project
        self.title = title
        self.result = result
        self.summary = summary
        self.origin = origin
        self.endedAt = endedAt
        self.closedAt = closedAt
        self.closeReason = closeReason
        evidence = []
    }
}

/// Filters and a keyset cursor over completions, newest report first.
public struct WorkerCompletionQuery: Equatable, Sendable {
    public var projectIDs: Set<ProjectID>?
    public var results: Set<WorkerCompletionRecord.Result>?
    public var since: Date?
    public var until: Date?
    /// Case-insensitive substring over title, goal, summary, branch and project name.
    public var text: String?
    public var cursor: String?
    public var limit: Int

    public init(
        projectIDs: Set<ProjectID>? = nil, results: Set<WorkerCompletionRecord.Result>? = nil, since: Date? = nil,
        until: Date? = nil, text: String? = nil, cursor: String? = nil, limit: Int = 50,
    ) {
        self.projectIDs = projectIDs
        self.results = results
        self.since = since
        self.until = until
        self.text = text
        self.cursor = cursor
        self.limit = limit
    }
}

public struct WorkerCompletionPage: Equatable, Sendable {
    public var records: [WorkerCompletionRecord]
    /// Nil on the last page.
    public var nextCursor: String?

    public init(records: [WorkerCompletionRecord], nextCursor: String?) {
        self.records = records
        self.nextCursor = nextCursor
    }
}

/// A project that has completions, for the filter.
public struct WorkerCompletionProject: Equatable, Hashable, Sendable {
    public let projectID: ProjectID
    public let name: String
    public let count: Int

    public init(projectID: ProjectID, name: String, count: Int) {
        self.projectID = projectID
        self.name = name
        self.count = count
    }
}

/// The page's counters, computed in the database over every stored record. `totalCount` is the whole
/// table; the other values answer the basis filters (text, project, period) without the result filter,
/// so the result segments stay real facets.
public struct WorkerCompletionSummary: Equatable, Sendable {
    public var totalCount: Int
    public var basisCount: Int
    public var countsByResult: [WorkerCompletionRecord.Result: Int]
    /// Mean of `endedAt − startedAt` over the basis records that carry a start time.
    public var averageDuration: TimeInterval?
    public var projectCount: Int
    /// The project with the most basis records.
    public var leadingProject: String?

    public init(
        totalCount: Int = 0, basisCount: Int = 0,
        countsByResult: [WorkerCompletionRecord.Result: Int] = [:],
        averageDuration: TimeInterval? = nil, projectCount: Int = 0, leadingProject: String? = nil,
    ) {
        self.totalCount = totalCount
        self.basisCount = basisCount
        self.countsByResult = countsByResult
        self.averageDuration = averageDuration
        self.projectCount = projectCount
        self.leadingProject = leadingProject
    }

    public func count(_ result: WorkerCompletionRecord.Result) -> Int {
        countsByResult[result] ?? 0
    }

    /// Share of successful records in the basis, 0…1.
    public var successShare: Double? {
        basisCount > 0 ? Double(count(.success)) / Double(basisCount) : nil
    }

    public var isEmpty: Bool {
        basisCount == 0
    }
}

public enum WorkerCompletionQueryError: Error, Equatable {
    case invalidCursor
}

public protocol WorkerCompletionPersistence: Sendable {
    /// Durable on return; the same ID replaces the earlier record.
    func saveCompletion(_ record: WorkerCompletionRecord) async throws
    func completion(id: String) async throws -> WorkerCompletionRecord?
    /// Takes back a record whose close did not happen; nothing when the ID is unknown.
    func removeCompletion(id: String) async throws
    func completions(_ query: WorkerCompletionQuery) async throws -> WorkerCompletionPage
    func completionProjects() async throws -> [WorkerCompletionProject]
    /// Counters over all stored records and over the given basis filters, for the page's KPIs. One
    /// aggregate query per filter change, never per page.
    func completionSummary(_ query: WorkerCompletionQuery) async throws -> WorkerCompletionSummary
}

/// Orchestration tasks of closed tiles, kept outside the orchestration document (26.10.2026: 658 live
/// tasks of closed tiles and 256 archive entries filled it to its limit). A task leaves the document
/// only after its copy here was read back unchanged, and returns when its session opens again.
public protocol OrchestrationTaskHistoryPersistence: Sendable {
    /// Upserts by task ID, then reads every copy back; throws unless all equal the given tasks. Before
    /// the first copy and before each later one the stored orchestration document is backed up.
    func parkTasks(_ tasks: [OrchestrationTask], at date: Date) async throws
    /// Parked tasks owned by `sessions`, or with the given IDs, or of one project.
    func parkedTasks(sessions: Set<SessionID>) async throws -> [OrchestrationTask]
    func parkedTasks(ids: Set<OrchestrationTaskID>?, projectID: ProjectID?) async throws -> [OrchestrationTask]
    func removeParkedTasks(_ ids: Set<OrchestrationTaskID>) async throws
    func parkedSessionIDs() async throws -> Set<SessionID>
}
