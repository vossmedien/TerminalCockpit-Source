import CoreDomain
import Foundation

public enum BoardRepositorySync {
    /// The column a synced issue starts in: the lead writes its briefing there.
    public static let column = BoardColumn.briefing
    /// How often one repository's open issues are read. The read is conditional (ETag): an unchanged first page
    /// answers 304 and costs nothing of the REST budget.
    public static let interval: TimeInterval = 5 * 60
    /// Ceiling of additions per pass (each costs two GraphQL calls); a larger backlog follows on the next passes.
    public static let addsPerPass = 10

    /// The repositories due for a read, in the given order: never read in this run or read `interval` ago. The
    /// intake repository has its own pass (its issues start in „Eingang“) and is never synced here.
    public static func due(
        _ repositories: [String], lastRead: [String: Date], intake: String?, now: Date,
        interval: TimeInterval = interval,
    ) -> [String] {
        repositories.filter { repository in
            let name = repository.lowercased()
            guard name != intake?.lowercased() else { return false }
            return lastRead[name].map { now.timeIntervalSince($0) >= interval } ?? true
        }
    }

    /// Open issues the listing does not hold, without those already added in this run (the listing catches up
    /// with them on its next read); repository names compare without case, at most `limit`.
    public static func missing(
        open: [BoardIssueReference], listed: [BoardItem], added: Set<String>, limit: Int = addsPerPass,
    ) -> [BoardIssueReference] {
        let known = Set(listed.map { key($0.reference) }).union(added)
        var seen = Set<String>()
        return Array(open.filter { known.contains(key($0)) == false && seen.insert(key($0)).inserted }.prefix(limit))
    }

    /// The same issue under any spelling of its repository.
    public static func key(_ reference: BoardIssueReference) -> String {
        reference.text.lowercased()
    }
}
