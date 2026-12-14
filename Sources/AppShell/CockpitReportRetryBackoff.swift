import Foundation

/// A pending report is tried again after 5 s, 10 s, ... up to 60 s while it stays pending. 39
/// undeliverable reports were each re-delivered every 10-s pass on the main actor (1704:
/// `deliverWorkerReport` ~3 % of the main thread). A new report file is tried at once; a
/// delivered one leaves the listing and its entry is dropped.
@MainActor
enum CockpitReportRetryBackoff {
    static let maximumDelay: TimeInterval = 60
    private static var entries: [String: (attempts: Int, nextAt: Date)] = [:]

    static func isDue(_ report: String, now: Date = Date()) -> Bool {
        (entries[report]?.nextAt ?? .distantPast) <= now
    }

    static func noteAttempt(_ report: String, now: Date = Date()) {
        let attempts = (entries[report]?.attempts ?? 0) + 1
        let delay = min(maximumDelay, 5 * pow(2, Double(attempts - 1)))
        entries[report] = (attempts, now.addingTimeInterval(delay))
    }

    static func retain(_ pending: Set<String>) {
        entries = entries.filter { pending.contains($0.key) }
    }
}
