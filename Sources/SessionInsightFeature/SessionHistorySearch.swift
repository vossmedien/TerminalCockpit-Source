import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// "In which session was X discussed or decided?": a literal, case-insensitive full-text search over
/// the CLIs' own session records (Claude Code transcripts, Codex rollouts). Read-only: no index, no
/// copy, no writes. User and assistant text only; tool calls and results, reasoning, injected
/// instructions and subagent transcripts are not searched. Newest files first, one hit per record,
/// each page inside a time budget, with a cursor where it stopped.
public struct SessionHistorySearch: Sendable {
    public struct Limits: Sendable {
        /// Newest files a listing keeps; older ones are counted as `unreachableFiles`.
        public var files = 20000
        /// Claude's biggest lines (`ClaudeTranscript.oversizedLineTailBytes`); longer ones are skipped.
        public var lineBytes = 4_000_000
        public var hits = 50

        public init() {}
    }

    public var limits = Limits()
    private let discover: @Sendable () -> [SessionHistorySource]

    public init(sources: [SessionHistorySource]) {
        discover = { sources }
    }

    private init(discover: @escaping @Sendable () -> [SessionHistorySource]) {
        self.discover = discover
    }

    /// The standard sources, discovered when listed (off the main actor).
    public static func standard() -> Self {
        Self { SessionHistorySource.standard() }
    }

    /// Every record file of the sources, newest first. Reads the file system.
    public func listing() -> SessionHistoryListing {
        var files = discover().flatMap(SessionHistoryListing.files(in:))
        files.sort(by: SessionHistoryListing.File.precedes)
        return SessionHistoryListing(
            files: Array(files.prefix(limits.files)), unreachableFiles: max(0, files.count - limits.files),
        )
    }

    /// One page: blocking file reads, never on the main actor. `listing` lets consecutive pages
    /// share one listing; without it the page lists the sources itself.
    public func page(_ request: SessionHistoryRequest, in listing: SessionHistoryListing? = nil) throws
        -> SessionHistoryPage {
        let deadline = ContinuousClock.now.advanced(by: request.timeBudget)
        let matcher = try SessionHistoryMatcher(query: request.query)
        let cursor = try request.cursor.map(SessionHistoryCursor.init(encoded:))
        let listing = listing ?? self.listing()
        var run = Run(limit: min(max(request.limit, 1), limits.hits))
        for (file, start) in listing.order(after: cursor) {
            // A page always reads something, so a zero budget still moves the cursor.
            if run.touchedFiles > 0, ContinuousClock.now >= deadline {
                run.budgetExhausted = true
                run.next = SessionHistoryCursor(file: file, offset: start)
                break
            }
            run.touchedFiles += 1
            let head = SessionHistoryHead.read(
                file, lineBytes: limits.lineBytes, folder: request.scope.folders != nil,
            )
            guard !head.isSubagent,
                  request.scope.includes(nativeID: head.nativeID, workingDirectory: head.workingDirectory) else {
                continue
            }
            run.inspectedFiles += 1
            if let stop = scan(file, from: start, head: head, matcher: matcher, until: deadline, run: &run) {
                run.next = SessionHistoryCursor(file: file, offset: stop)
                break
            }
        }
        return run.page(listing: listing)
    }

    /// The offset after the record where the page stopped, or nil when the file was read to its end.
    private func scan(
        _ file: SessionHistoryListing.File, from start: UInt64, head: SessionHistoryHead,
        matcher: SessionHistoryMatcher, until deadline: ContinuousClock.Instant, run: inout Run,
    ) -> UInt64? {
        guard let handle = try? FileHandle(forReadingFrom: file.url) else { return nil }
        defer { try? handle.close() }
        var reader = SessionHistoryLineReader(handle: handle, offset: start, maximumLineBytes: limits.lineBytes)
        while let line = reader.next() {
            switch line {
            case .oversized:
                run.skippedLines += 1
            case let .record(range, lineStart):
                if let hit = reader.withRecord(range, {
                    matcher.hit(in: $0, start: lineStart, file: file, head: head)
                }) {
                    run.hits.append(hit)
                }
            }
            if run.hits.count >= run.limit {
                run.truncated = true
                return reader.offset
            }
            if ContinuousClock.now >= deadline {
                run.budgetExhausted = true
                return reader.offset
            }
        }
        return nil
    }

    private struct Run {
        let limit: Int
        var hits: [SessionHistoryHit] = []
        var touchedFiles = 0
        var inspectedFiles = 0
        var skippedLines = 0
        var truncated = false
        var budgetExhausted = false
        var next: SessionHistoryCursor?

        func page(listing: SessionHistoryListing) -> SessionHistoryPage {
            SessionHistoryPage(
                hits: hits, truncated: truncated, budgetExhausted: budgetExhausted, nextCursor: next?.encoded,
                inspectedFiles: inspectedFiles, listedFiles: listing.count, skippedLines: skippedLines,
                unreachableFiles: listing.unreachableFiles,
            )
        }
    }
}

public struct SessionHistoryRequest: Sendable {
    public var query: String
    public var scope: SessionHistoryScope
    /// `nextCursor` of the previous page with the same query and scope.
    public var cursor: String?
    public var limit: Int
    public var timeBudget: Duration

    public init(
        query: String, scope: SessionHistoryScope = .all, cursor: String? = nil, limit: Int = 20,
        timeBudget: Duration = .seconds(2),
    ) {
        self.query = query
        self.scope = scope
        self.cursor = cursor
        self.limit = limit
        self.timeBudget = timeBudget
    }
}

public struct SessionHistoryHit: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable {
        case user
        case assistant
    }

    public let provider: SessionHistorySource.Format
    /// Claude's session ID or Codex's thread ID: what a Cockpit session stores as `threadID`.
    public let nativeID: String?
    public let role: Role
    public let date: Date?
    public let workingDirectory: String?
    public let snippet: String
    public let matchOffset: Int?
    public let file: String
    /// Byte offset of the record in `file`.
    public let offset: UInt64
}

/// One page of hits and how complete it is, in the terms of the memory tools.
public struct SessionHistoryPage: Codable, Equatable, Sendable {
    public let hits: [SessionHistoryHit]
    /// The page reached its hit limit; later records may match too (continue with `nextCursor`).
    public let truncated: Bool
    /// The time budget ended the page before the oldest file (continue with `nextCursor`).
    public let budgetExhausted: Bool
    public let nextCursor: String?
    /// Files in scope this page read, whole or in part.
    public let inspectedFiles: Int
    /// Record files found before the scope check.
    public let listedFiles: Int
    /// Records over the line ceiling; never searched.
    public let skippedLines: Int
    /// Files beyond the listing ceiling (the oldest); no page reaches them.
    public let unreachableFiles: Int
}

public enum SessionHistoryError: Error, Equatable {
    /// Fewer than 2 or more than 200 characters.
    case invalidQuery
    case invalidCursor
}
