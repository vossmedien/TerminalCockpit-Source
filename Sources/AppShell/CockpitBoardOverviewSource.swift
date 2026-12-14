import BoardFeature
import CoreDomain
import Foundation
import Observation

/// The board items the overview shows. The composition root configures a reader over the board port
/// (the GitHub adapter or its cache) and the verdict handler; until then the lanes say that no board is
/// connected and everything else in the overview works without it. There is no polling here: the
/// overview reads once when it appears, the composition (`CockpitBoardComposition`) pushes changes with `publish`.
@MainActor
@Observable
final class CockpitBoardOverviewSource {
    typealias Reader = @Sendable () async throws -> [BoardOverviewEntry]
    typealias VerdictHandler = @MainActor (BoardIssueReference, BoardUserVerdict, BoardVerdictNote?) -> Void

    static let shared = CockpitBoardOverviewSource()

    private(set) var isConnected = false
    private(set) var entries: [BoardOverviewEntry] = []
    /// The last read failed; the lanes keep the previous entries and say so.
    private(set) var readFailed = false
    /// GitHub rejected the board token (TC#95); the lanes say so. Never holds the token itself.
    private(set) var tokenRejected = false
    /// GitHub's rate limit is used up (TC#198); the web says so with the reset time when the headers named one.
    private(set) var rateLimited = false
    private(set) var rateLimitResetAt: Date?
    /// When the board was last read without a failure; the web dashboard shows the age (ADR 0064, E12).
    /// Not observed: a new time alone redraws nothing.
    @ObservationIgnored private(set) var fetchedAt: Date?
    @ObservationIgnored private var reader: Reader?
    @ObservationIgnored private(set) var verdict: VerdictHandler?
    @ObservationIgnored private var isReading = false

    func configure(reader: Reader?, verdict: VerdictHandler?) {
        self.reader = reader
        self.verdict = verdict
        if isConnected != (reader != nil) {
            isConnected = reader != nil
        }
    }

    /// Reads the board once; a read in flight is not started twice.
    func refresh() async {
        guard let reader, !isReading else { return }
        isReading = true
        defer { isReading = false }
        do {
            let next = try await reader()
            publish(next)
        } catch {
            noteReadFailure()
        }
    }

    /// `tokenRejected` nil keeps what the last classified failure said (a plain re-read knows no cause).
    func noteReadFailure(tokenRejected: Bool? = nil) {
        if !readFailed {
            readFailed = true
        }
        if let tokenRejected {
            if self.tokenRejected != tokenRejected {
                self.tokenRejected = tokenRejected
            }
            clearRateLimit()
        }
    }

    /// The read failed on an empty GitHub rate limit; `resetAt` nil when no answer named the reset.
    func noteRateLimited(resetAt: Date?) {
        noteReadFailure()
        if tokenRejected {
            tokenRejected = false
        }
        if !rateLimited {
            rateLimited = true
        }
        if rateLimitResetAt != resetAt {
            rateLimitResetAt = resetAt
        }
    }

    private func clearRateLimit() {
        if rateLimited {
            rateLimited = false
        }
        if rateLimitResetAt != nil {
            rateLimitResetAt = nil
        }
    }

    /// Publishes only a real change (ADR 0046).
    func publish(_ next: [BoardOverviewEntry]) {
        fetchedAt = Date()
        if readFailed {
            readFailed = false
        }
        if tokenRejected {
            tokenRejected = false
        }
        clearRateLimit()
        if entries != next {
            entries = next
        }
    }

    /// Does not refresh the board-listing timestamp or connection state, as only a local proof changed.
    func publishEvidence(_ next: [BoardOverviewEntry]) {
        if entries != next {
            entries = next
        }
    }
}

/// The words and the optional pasted picture (JPEG) of a "Noch kaputt" (board plan §7.3).
struct BoardVerdictNote: Equatable, Sendable {
    var text: String
    var imageJPEG: Data?
}
