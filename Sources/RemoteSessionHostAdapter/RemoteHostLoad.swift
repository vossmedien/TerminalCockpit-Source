import Foundation

/// The last known load of each site (delegation 8a026ada): what the placement order and the tile read.
/// A reading comes from a short probe (one `ssh`, three seconds of `top`, nothing changed) or from the
/// full probe right before a placement. A site that does not answer has no CPU value and counts as full.
public final class RemoteHostLoadMonitor: @unchecked Sendable {
    public struct Reading: Equatable, Sendable {
        public let site: String
        public let cpuBusy: Double?
        public let sessionCount: Int
        public let maximumSessions: Int
        public let gameMode: Bool
        public let measuredAt: Date

        public init(
            site: String, cpuBusy: Double?, sessionCount: Int, maximumSessions: Int, gameMode: Bool, measuredAt: Date,
        ) {
            self.site = site
            self.cpuBusy = cpuBusy
            self.sessionCount = sessionCount
            self.maximumSessions = maximumSessions
            self.gameMode = gameMode
            self.measuredAt = measuredAt
        }

        /// Takes no new session now: unreachable, playing or at its limit.
        public var isFull: Bool {
            cpuBusy == nil || gameMode || sessionCount >= maximumSessions
        }

        public var load: RemoteSiteRanking.Load {
            RemoteSiteRanking.Load(name: site, cpuBusy: cpuBusy, full: isFull)
        }
    }

    public static let shared = RemoteHostLoadMonitor()

    private let lock = NSLock()
    private var cache: [String: Reading] = [:]

    public init() {}

    /// The cached readings without measuring, in no particular order.
    public func cached() -> [Reading] {
        lock.withLock { Array(cache.values) }
    }

    /// Fresh readings of `sites`, in their order; a reading older than `maxAge` is measured again, all
    /// stale sites at once. Blocks on `ssh`; callers run it off the main actor.
    public func readings(
        for sites: [RemoteHostSite], maxAge: TimeInterval = 90, now: Date = Date(),
        measure: @Sendable (RemoteHostSite) -> RemoteHostState? = { try? RemoteHostProbe(site: $0).load() },
    ) -> [Reading] {
        let stale = sites.filter { site in
            lock.withLock { cache[site.name].map { now.timeIntervalSince($0.measuredAt) > maxAge } ?? true }
        }
        let results = Results(count: stale.count)
        DispatchQueue.concurrentPerform(iterations: stale.count) { index in
            results.set(index, measure(stale[index]))
        }
        for (index, site) in stale.enumerated() {
            record(results.value(index), site: site, at: now)
        }
        return lock.withLock { sites.compactMap { cache[$0.name] } }
    }

    /// What one more worker adds until the next reading: a session and a few points of CPU, so a burst
    /// of starts spreads instead of all taking the site that was freest a minute ago.
    public static let placementEstimate = 0.05

    /// A worker just started on `site`: its cached reading counts it until the next measurement.
    public func notePlaced(on site: RemoteHostSite) {
        lock.withLock {
            guard let reading = cache[site.name] else { return }
            cache[site.name] = Reading(
                site: reading.site, cpuBusy: reading.cpuBusy.map { min(1, $0 + Self.placementEstimate) },
                sessionCount: reading.sessionCount + 1, maximumSessions: reading.maximumSessions,
                gameMode: reading.gameMode, measuredAt: reading.measuredAt,
            )
        }
    }

    /// Keeps a probe's state (nil: the site did not answer).
    public func record(_ state: RemoteHostState?, site: RemoteHostSite, at now: Date = Date()) {
        let reading = Reading(
            site: site.name, cpuBusy: state?.cpuBusy, sessionCount: state?.sessionCount ?? 0,
            maximumSessions: site.maximumSessions, gameMode: state?.gameMode ?? false, measuredAt: now,
        )
        lock.withLock { cache[site.name] = reading }
    }

    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [RemoteHostState?]

        init(count: Int) {
            values = Array(repeating: nil, count: count)
        }

        func set(_ index: Int, _ value: RemoteHostState?) {
            lock.withLock { values[index] = value }
        }

        func value(_ index: Int) -> RemoteHostState? {
            lock.withLock { values[index] }
        }
    }
}

extension RemoteHostProbe {
    /// `$1` host folder, `$2` helper. Only load, game mode and sessions; no login environment.
    static let loadScript = #"""
    idle="$(top -l 2 -n 0 -s 3 | awk '/CPU usage/ {v=$7} END {sub("%","",v); print v}')"
    echo "idle=$idle"
    if pgrep -x "World of Warcraft" >/dev/null 2>&1; then echo game=1; else echo game=0; fi
    sessions="$(TERMINAL_COCKPIT_PTY_HOST_DIR="$1" "$2" list 2>/dev/null | grep -c '"key"' || true)"
    echo "sessions=$sessions"
    """#

    /// The short load probe; nil CPU when `top` reported nothing.
    public func load() throws -> RemoteHostState? {
        let output = try RemoteCommandRunner(site: site).remote(
            Self.loadScript, [site.remoteHostDirectory, site.remoteRelayExecutable],
        )
        guard output.contains("idle="), !output.contains("idle=\n") else { return nil }
        return Self.parse(output)
    }
}
