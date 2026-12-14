import CoreDomain
import Foundation
import Observation
import os
import SessionFeature

@MainActor
@Observable
final class CockpitAgentProcessCeiling {
    static let shared = CockpitAgentProcessCeiling()
    static let key = "cockpit.sessions.agent-ceiling"
    static let defaultLimit = 24
    static let accepted = 8 ... 200
    /// The rest an idle session gets while the ceiling is exceeded.
    static let shortenedQuiet: TimeInterval = 2 * 60

    /// Running agent CLIs at the last maintenance pass; nil before the first.
    private(set) var running: Int?
    /// The setting as read at the last pass, observed like the count.
    private(set) var limit: Int

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
        limit = Self.readLimit(defaults)
    }

    private static func readLimit(_ defaults: UserDefaults) -> Int {
        (defaults.object(forKey: key) as? Int).flatMap { accepted.contains($0) ? $0 : nil } ?? defaultLimit
    }

    var isExceeded: Bool {
        running.map { $0 > limit } ?? false
    }

    func observe(running count: Int) {
        let configured = Self.readLimit(defaults)
        guard running != count || limit != configured else { return }
        let wasExceeded = isExceeded
        if limit != configured {
            limit = configured
        }
        running = count
        let exceeded = isExceeded, ceiling = limit
        if exceeded != wasExceeded {
            CockpitResourceSleepLog.logger.notice("""
            agent ceiling \(exceeded ? "exceeded" : "kept", privacy: .public): \
            \(count, privacy: .public) of \(ceiling, privacy: .public)
            """)
        }
    }

    /// The normal rest interval, or the shortened one while too many agents run.
    func quietPeriod(_ normal: TimeInterval) -> TimeInterval {
        isExceeded ? min(normal, Self.shortenedQuiet) : normal
    }
}

/// How many sessions one resource-sleep pass sleeps or probes, and which blockers kept a tile awake.
@MainActor
enum CockpitResourceSleepBatch {
    static let limit = 3
    static let maximum = 12

    static func limit(running: Int?, ceiling: Int) -> Int {
        min(maximum, max(limit, (running ?? 0) - ceiling))
    }

    /// Last logged blockers per tile; logged again only when they change (one tile id and a few words each).
    static var loggedBlockers: [SessionID: Set<SessionSleepBlocker>] = [:]
    static var loggedReasons: [SessionID: String] = [:]

    /// Forgets tiles that left the hot list.
    static func retain(_ ids: Set<SessionID>) {
        loggedBlockers = loggedBlockers.filter { ids.contains($0.key) }
        loggedReasons = loggedReasons.filter { ids.contains($0.key) }
    }

    static func noteBlockers(_ id: SessionID, _ blockers: Set<SessionSleepBlocker>, reason: String? = nil) {
        guard !blockers.isEmpty, loggedBlockers[id] != blockers || loggedReasons[id] != reason else { return }
        loggedBlockers[id] = blockers
        loggedReasons[id] = reason
        let words = blockers.map(\.rawValue).sorted().joined(separator: ",")
        let line = "sleep held \(id.rawValue.uuidString): \(words)" + (reason.map { " (\($0))" } ?? "")
        CockpitResourceSleepLog.logger.notice("\(line, privacy: .public)")
    }
}

extension CockpitRootView {
    /// Tiles whose agent CLI runs now, open or closed; a sleeping or stopped tile runs none.
    func runningAgentCount() -> Int {
        allWorkspaceSessions.reduce(0) { count, session in
            count + (runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true ? 1 : 0)
        }
    }
}
