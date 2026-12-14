import Foundation

/// A bounded, read-only view of the Mac's completion archive ("Abschlüsse"). Completions outlive
/// their sessions, so the phone can still show what a worker delivered after its tile closed.
///
/// The digest travels inside `CompanionOrchestratorSnapshot` instead of a new `CompanionItemKind`:
/// an older iPhone that does not know a new kind would abort the whole state-zone read. Unknown
/// fields are ignored, so adding this optional field stays backward compatible.
public struct CompanionCompletionDigest: Codable, Equatable, Sendable {
    public enum Outcome: String, CaseIterable, Sendable {
        case success = "erfolg"
        case partial = "teilweise"
        case aborted = "abbruch"
    }

    public struct Entry: Codable, Equatable, Identifiable, Sendable {
        /// The delegation ID, or the resting session's synthetic ID.
        public let id: String
        public let project: String
        public let title: String
        /// One of `Outcome.rawValue`; kept as text so a future Mac value still decodes.
        public let result: String
        public let acceptance: String?
        public let summary: String
        public let nextStep: String?
        public let branch: String?
        public let revision: String?
        public let provider: String?
        public let model: String?
        public let effort: String?
        /// `lead-worker`, `external-worker` or `session`.
        public let origin: String
        /// The session while it is still mirrored; nil once the Mac removed it.
        public let sessionID: UUID?
        public let startedAt: Date?
        /// When the worker reported; the list is ordered by it.
        public let endedAt: Date
        public let closedAt: Date

        public init(
            id: String, project: String, title: String, result: String, acceptance: String? = nil,
            summary: String, nextStep: String? = nil, branch: String? = nil, revision: String? = nil,
            provider: String? = nil, model: String? = nil, effort: String? = nil, origin: String,
            sessionID: UUID? = nil, startedAt: Date? = nil, endedAt: Date, closedAt: Date,
        ) {
            self.id = id
            self.project = project
            self.title = title
            self.result = result
            self.acceptance = acceptance
            self.summary = summary
            self.nextStep = nextStep
            self.branch = branch
            self.revision = revision
            self.provider = provider
            self.model = model
            self.effort = effort
            self.origin = origin
            self.sessionID = sessionID
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.closedAt = closedAt
        }

        public var outcome: Outcome? {
            Outcome(rawValue: result)
        }

        /// `provider · model · effort`, skipping what the Mac did not record.
        public var executionLine: String? {
            let parts = [provider, model, effort].compactMap { value in
                value?.trimmingCharacters(in: .whitespacesAndNewlines).nilWhenEmpty
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }

    /// When the Mac built this digest; the phone labels it as "Stand".
    public let generatedAt: Date
    /// Newest report first, capped by the Mac.
    public let entries: [Entry]
    /// Every stored completion, not only the mirrored entries.
    public let totalCount: Int
    /// The result-filter basis; without filters this equals `totalCount`.
    public let basisCount: Int
    public let successCount: Int
    public let partialCount: Int
    public let abortedCount: Int
    public let averageDuration: TimeInterval?
    public let projectCount: Int
    public let leadingProject: String?

    public init(
        generatedAt: Date, entries: [Entry], totalCount: Int, basisCount: Int, successCount: Int,
        partialCount: Int, abortedCount: Int, averageDuration: TimeInterval?, projectCount: Int,
        leadingProject: String?,
    ) {
        self.generatedAt = generatedAt
        self.entries = entries
        self.totalCount = totalCount
        self.basisCount = basisCount
        self.successCount = successCount
        self.partialCount = partialCount
        self.abortedCount = abortedCount
        self.averageDuration = averageDuration
        self.projectCount = projectCount
        self.leadingProject = leadingProject
    }

    public var hasMore: Bool {
        totalCount > entries.count
    }

    /// Share of successful records in the basis, 0…1.
    public var successShare: Double? {
        basisCount > 0 ? Double(successCount) / Double(basisCount) : nil
    }

    /// A shorter digest for the orchestrator envelope's size ladder. Never grows.
    public func limited(to maximum: Int) -> Self {
        guard maximum < entries.count else { return self }
        return .init(
            generatedAt: generatedAt, entries: Array(entries.prefix(max(0, maximum))),
            totalCount: totalCount, basisCount: basisCount, successCount: successCount,
            partialCount: partialCount, abortedCount: abortedCount, averageDuration: averageDuration,
            projectCount: projectCount, leadingProject: leadingProject,
        )
    }
}

private extension String {
    var nilWhenEmpty: String? {
        isEmpty ? nil : self
    }
}
