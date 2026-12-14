import CoreDomain
import Foundation
import PersistenceAPI

/// Worker completions, one row per delegation, read newest report first in keyset pages.
struct CompletionStore {
    static let maximumPage = 200
    let connection: SQLiteConnection

    func save(_ record: WorkerCompletionRecord) throws {
        let payload = try Self.encode(record)
        let statement = try connection.prepare(
            "INSERT OR REPLACE INTO cockpit_completions "
                + "(id, project_id, project_name, result, ended_at, closed_at, payload) VALUES (?, ?, ?, ?, ?, ?, ?)",
        )
        try statement.bind(record.id, at: 1)
        try statement.bind(record.projectID?.rawValue.uuidString, at: 2)
        try statement.bind(record.project, at: 3)
        try statement.bind(record.result.rawValue, at: 4)
        try statement.bind(record.endedAt.timeIntervalSince1970, at: 5)
        try statement.bind(record.closedAt.timeIntervalSince1970, at: 6)
        try statement.bind(payload, at: 7)
        try statement.run()
    }

    func record(id: String) throws -> WorkerCompletionRecord? {
        let statement = try connection.prepare("SELECT payload FROM cockpit_completions WHERE id = ?")
        try statement.bind(id, at: 1)
        guard try statement.next(), let payload = statement.text(at: 0) else { return nil }
        return try Self.decode(payload)
    }

    func remove(id: String) throws {
        let statement = try connection.prepare("DELETE FROM cockpit_completions WHERE id = ?")
        try statement.bind(id, at: 1)
        try statement.run()
    }

    func page(_ query: WorkerCompletionQuery) throws -> WorkerCompletionPage {
        let limit = min(max(query.limit, 1), Self.maximumPage)
        var clauses: [String] = []
        var values: [Value] = []
        Self.appendFilters(query, includeResult: true, to: &clauses, values: &values)
        if let cursor = query.cursor {
            let (endedAt, id) = try Self.decodeCursor(cursor)
            clauses.append("(ended_at < ? OR (ended_at = ? AND id < ?))")
            values += [.double(endedAt), .double(endedAt), .text(id)]
        }
        let filter = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
        let statement = try connection.prepare(
            "SELECT payload FROM cockpit_completions\(filter) ORDER BY ended_at DESC, id DESC LIMIT ?",
        )
        try bind(values + [.integer(limit + 1)], to: statement)
        var records: [WorkerCompletionRecord] = []
        while try statement.next() {
            guard let payload = statement.text(at: 0) else { continue }
            try records.append(Self.decode(payload))
        }
        let more = records.count > limit
        records = Array(records.prefix(limit))
        return .init(records: records, nextCursor: more ? records.last.map(Self.cursor) : nil)
    }

    /// `totalCount` counts the whole table; every other number answers the basis filters without the
    /// result filter. `startedAt` lives in the JSON payload, so the mean run time reads it with
    /// `json_extract` instead of a schema migration (decision 28.10.2026).
    func summary(_ query: WorkerCompletionQuery) throws -> WorkerCompletionSummary {
        var clauses: [String] = []
        var values: [Value] = []
        Self.appendFilters(query, includeResult: false, to: &clauses, values: &values)
        let filter = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")

        let total = try connection.prepare("SELECT COUNT(*) FROM cockpit_completions")
        _ = try total.next()
        let totalCount = total.integer(at: 0)

        let statement = try connection.prepare(
            "SELECT COUNT(*), "
                + "SUM(result = 'erfolg'), SUM(result = 'teilweise'), SUM(result = 'abbruch'), "
                + "COUNT(DISTINCT project_name), "
                + "AVG(CASE WHEN json_extract(payload, '$.startedAt') IS NOT NULL THEN ended_at - ? "
                + "- json_extract(payload, '$.startedAt') END) "
                + "FROM cockpit_completions\(filter)",
        )
        try bind([.double(Self.referenceDateOffset)] + values, to: statement)
        guard try statement.next() else { return .init(totalCount: totalCount) }
        var summary = WorkerCompletionSummary(
            totalCount: totalCount,
            basisCount: statement.integer(at: 0),
            countsByResult: [
                .success: statement.integer(at: 1),
                .partial: statement.integer(at: 2),
                .aborted: statement.integer(at: 3),
            ],
            averageDuration: statement.double(at: 5),
            projectCount: statement.integer(at: 4),
        )
        let leading = try connection.prepare(
            "SELECT project_name FROM cockpit_completions\(filter) "
                + "GROUP BY project_name ORDER BY COUNT(*) DESC, project_name ASC LIMIT 1",
        )
        try bind(values, to: leading)
        if try leading.next() {
            summary.leadingProject = leading.text(at: 0)
        }
        return summary
    }

    func projects() throws -> [WorkerCompletionProject] {
        // SQLite takes the bare column from the row that holds MAX(): the newest name of the project.
        let statement = try connection.prepare(
            "SELECT project_id, project_name, COUNT(*), MAX(ended_at) FROM cockpit_completions "
                + "WHERE project_id IS NOT NULL GROUP BY project_id ORDER BY MAX(ended_at) DESC",
        )
        var projects: [WorkerCompletionProject] = []
        while try statement.next() {
            guard let raw = statement.text(at: 0), let id = UUID(uuidString: raw) else { continue }
            projects.append(.init(
                projectID: ProjectID(rawValue: id), name: statement.text(at: 1) ?? "", count: statement.integer(at: 2),
            ))
        }
        return projects
    }
}

extension CompletionStore {
    /// The filters page and summary share; the result filter stays out of the summary's basis.
    static func appendFilters(
        _ query: WorkerCompletionQuery, includeResult: Bool, to clauses: inout [String], values: inout [Value],
    ) {
        if let since = query.since {
            clauses.append("ended_at >= ?")
            values.append(.double(since.timeIntervalSince1970))
        }
        if let until = query.until {
            clauses.append("ended_at < ?")
            values.append(.double(until.timeIntervalSince1970))
        }
        if let projects = query.projectIDs {
            clauses.append(membership("project_id", count: projects.count))
            values += projects.map { .text($0.rawValue.uuidString) }
        }
        if includeResult, let results = query.results {
            clauses.append(membership("result", count: results.count))
            values += results.map { .text($0.rawValue) }
        }
        guard let term = query.text?.trimmingCharacters(in: .whitespacesAndNewlines), !term.isEmpty else { return }
        let pattern = "%" + escapeLike(term) + "%"
        let fields = ["$.title", "$.goal", "$.summary", "$.branch"].map {
            "lower(COALESCE(json_extract(payload, '\($0)'), '')) LIKE lower(?) ESCAPE '\\'"
        }
        clauses.append("(lower(project_name) LIKE lower(?) ESCAPE '\\' OR " + fields.joined(separator: " OR ") + ")")
        values.append(.text(pattern))
        values += fields.map { _ in .text(pattern) }
    }

    /// `%`, `_` and the escape character itself stay literal in a search term.
    static func escapeLike(_ term: String) -> String {
        term.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    /// JSON dates encode as seconds since 2001; `ended_at` is seconds since 1970.
    static let referenceDateOffset = Date.timeIntervalBetween1970AndReferenceDate
}

extension CompletionStore {
    enum Value {
        case text(String)
        case double(Double)
        case integer(Int)
    }

    func bind(_ values: [Value], to statement: SQLiteStatement) throws {
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case let .text(text): try statement.bind(text, at: index)
            case let .double(number): try statement.bind(number, at: index)
            case let .integer(number): try statement.bind(number, at: index)
            }
        }
    }

    static func membership(_ column: String, count: Int) -> String {
        count == 0 ? "0" : "\(column) IN (" + Array(repeating: "?", count: count).joined(separator: ", ") + ")"
    }

    /// The report time's exact bits and the ID: a cursor survives equal report times.
    static func cursor(_ record: WorkerCompletionRecord) -> String {
        String(record.endedAt.timeIntervalSince1970.bitPattern, radix: 16) + "|" + record.id
    }

    static func decodeCursor(_ cursor: String) throws -> (Double, String) {
        let parts = cursor.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, let bits = UInt64(parts[0], radix: 16), !parts[1].isEmpty else {
            throw WorkerCompletionQueryError.invalidCursor
        }
        return (Double(bitPattern: bits), parts[1])
    }

    static func encode(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let text = try String(data: encoder.encode(value), encoding: .utf8) else {
            throw SQLitePersistenceError.corruptData("completion")
        }
        return text
    }

    static func decode(_ payload: String) throws -> WorkerCompletionRecord {
        try JSONDecoder().decode(WorkerCompletionRecord.self, from: Data(payload.utf8))
    }
}

/// Read-only access for the MCP helper, a second process: it opens the app's database without
/// migrating it and only ever reads completions. Missing table (older app) reads as no completions.
public struct SQLiteCompletionReader: Sendable {
    let databaseURL: URL

    public init(databaseURL: URL) {
        self.databaseURL = databaseURL
    }

    public func page(_ query: WorkerCompletionQuery) throws -> WorkerCompletionPage {
        try store()?.page(query) ?? WorkerCompletionPage(records: [], nextCursor: nil)
    }

    public func projects() throws -> [WorkerCompletionProject] {
        try store()?.projects() ?? []
    }

    private func store() throws -> CompletionStore? {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else { return nil }
        let connection = try SQLiteConnection(url: databaseURL, readOnly: true)
        return try DatabaseMigrator.userVersion(connection) >= 22 ? CompletionStore(connection: connection) : nil
    }
}
