import Foundation

/// Coverage says what the selected mail program actually enumerated, never what it might contain.
public enum MailSearchCompleteness: String, Codable, Equatable, Sendable {
    case complete
    case partial
    case unknown
}

public enum MailSearchCoverageIssue: String, Codable, Equatable, Hashable, Sendable {
    case adapterDidNotReportCoverage
    case unreadableAccount
    case unreadableMailbox
    case accountEnumerationTruncated
    case mailboxEnumerationTruncated
    case hierarchyTruncated
    case messageEnumerationTruncated
    case resultLimitReached
    case missingReceivedDate
    case latestTie
}

/// Bounded metadata results with explicit uncertainty for future latest resolution.
public struct MailSearchResult: Codable, Equatable, Sendable {
    public static let maximumMessageCount = MailQuery.maximumResultCount
    public static let maximumCoverageIssueCount = 16
    public let messages: [MailMessageSnapshot]
    public let completeness: MailSearchCompleteness
    public let coverageIssues: [MailSearchCoverageIssue]
    public let observedAt: Date

    public init(
        messages: [MailMessageSnapshot], completeness: MailSearchCompleteness,
        coverageIssues: [MailSearchCoverageIssue] = [], observedAt: Date,
    ) {
        let wasTruncated = messages.count > Self.maximumMessageCount
        let messages = Array(messages.prefix(Self.maximumMessageCount))
        var issues = Set(coverageIssues)
        var completeness = completeness
        if wasTruncated {
            issues.insert(.resultLimitReached)
            completeness = .partial
        }
        self.messages = messages
        self.completeness = completeness
        self.coverageIssues = Array(issues.sorted { $0.rawValue < $1.rawValue }
            .prefix(Self.maximumCoverageIssueCount))
        self.observedAt = observedAt
    }
}
