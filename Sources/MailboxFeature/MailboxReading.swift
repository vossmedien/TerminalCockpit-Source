import AutomationDomain
import Foundation

/// Read-only boundary for a selectable mail program. It intentionally has no mutation operations.
public protocol MailboxReading: Sendable {
    var program: MailProgramDescriptor { get }
    func discover() async throws -> MailSourceCatalog
    func search(_ query: MailQuery) async throws -> [MailMessageSnapshot]
    func searchResult(_ query: MailQuery) async throws -> MailSearchResult
    func message(for reference: MailMessageReference) async throws -> MailMessageSnapshot
}

public extension MailboxReading {
    func searchResult(_ query: MailQuery) async throws -> MailSearchResult {
        try await .init(
            messages: search(query), completeness: .unknown,
            coverageIssues: [.adapterDidNotReportCoverage], observedAt: Date(),
        )
    }
}

public enum MailboxReadError: Error, Equatable, LocalizedError, Sendable {
    case unavailable
    case accessDenied
    case timedOut
    case cancelled
    case malformedResponse
    case notFound
    case unsupportedAccount

    public var errorDescription: String? {
        switch self {
        case .unavailable: "Die Mailquelle ist nicht verfügbar."
        case .accessDenied: "Der Zugriff auf die Mailquelle wurde nicht erlaubt."
        case .timedOut: "Die Mailquelle hat nicht rechtzeitig geantwortet."
        case .cancelled: "Die Mailabfrage wurde abgebrochen."
        case .malformedResponse: "Die Mailquelle hat keine lesbare Antwort geliefert."
        case .notFound: "Die ausgewählte Nachricht ist nicht mehr auffindbar."
        case .unsupportedAccount: "Das ausgewählte Mailkonto ist in dieser Quelle nicht verfügbar."
        }
    }
}
