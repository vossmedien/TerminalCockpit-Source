import CockpitInboxFeature
import CoreDomain
import CryptoKit
import Foundation

/// TC#398: a report notice reached the VSMCrawler lead four times for 14254ae7. Its once-only rule hung on the
/// journal intent alone, and the same notice exists under several intents: the base one, `…@<thread>` after a
/// lead change (which rejects the base one, so `sent(<base>)` reads "not sent" again) and `…@report:<file>` from
/// the closed-tile path. This book is the one answer across all of them: a delegation's report content (outcome,
/// summary, path, next step) that reached a lead once is never sent again, by any path, also after a restart.
/// A report with other content (a correction round, a stop's end report and the worker's own one) is new.
/// Kept in the delegation folder, bounded to the newest `limit` entries; a lost book only falls back to the
/// journal checks that ran before.
final class CockpitExternalReportNoticeLedger: @unchecked Sendable {
    /// A test runner never touches the app's book (as `CockpitBoardReviewClock.defaultFile`) and keeps nothing
    /// across tests; a test that checks the book passes its own.
    static let shared = CockpitBoardReviewClock.defaultFile() == nil
        ? CockpitExternalReportNoticeLedger(file: nil, keeps: false)
        : CockpitExternalReportNoticeLedger(
            file: DelegationInbox.standard.directory.appending(path: "external-report-notices.json"),
        )
    static let limit = 500

    private let lock = NSLock()
    private let file: URL?
    private let keeps: Bool
    private var keys: [String]?

    /// `file` nil keeps the book in memory (tests); `keeps` false remembers nothing.
    init(file: URL?, keeps: Bool = true) {
        self.file = file
        self.keeps = keeps
    }

    /// The delegation plus a digest of the report's content; never the text itself (it may name a repository).
    static func key(_ report: DelegationReport) -> String {
        let fields = [
            report.outcome?.rawValue ?? DelegationOutcome.success.rawValue, report.summary, report.path ?? "",
            report.nextStep ?? "",
        ]
        let digest = SHA256.hash(data: Data(fields.joined(separator: "\u{1F}").utf8))
            .prefix(16).map { String(format: "%02x", $0) }.joined()
        return report.delegationID.lowercased() + "|" + digest
    }

    func delivered(_ report: DelegationReport) -> Bool {
        lock.withLock { loaded().contains(Self.key(report)) }
    }

    func record(_ report: DelegationReport) {
        guard keeps else { return }
        lock.withLock {
            var current = loaded()
            let key = Self.key(report)
            guard !current.contains(key) else { return }
            current.append(key)
            current = Array(current.suffix(Self.limit))
            keys = current
            guard let file, let data = try? JSONEncoder().encode(current) else { return }
            try? data.write(to: file, options: .atomic)
        }
    }

    private func loaded() -> [String] {
        if let keys {
            return keys
        }
        let read = file.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        keys = read
        return read
    }
}
