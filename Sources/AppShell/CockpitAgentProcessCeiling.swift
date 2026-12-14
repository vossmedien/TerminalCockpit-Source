import CoreDomain
import Foundation
import Observation
import os
import SessionFeature

/// The soft ceiling of agent CLIs the Cockpit's tiles run at once on this Mac (user decision 22.11.2026:
/// soft, default 24). Above it no start waits: idle sessions sleep after a short rest instead of their
/// normal one, and every sleep fence (goal, turn, question, input, lead duty, focus) still applies.
/// The count is published only on change, for the settings row and the toolbar badge.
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

    /// Above the agent ceiling a pass takes up to the excess, at most `maximum`: three a pass left 98 agents
    /// over the ceiling awake for an hour (TC#210). Every step still passes all sleep fences.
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

    /// Without this a tile that never slept was indistinguishable from one the pass never reached
    /// (22.11.2026: no sleep line in six hours with 40 idle tiles). Logs a changed, non-empty blocker set (or reason)
    /// once. An
    /// empty read keeps the entry, so a candidate check
    /// and the completion probe that follows it do not alternate the same line every pass.
    /// `reason` names the source in structural words (TC#210: "unknown" alone said nothing about why).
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
