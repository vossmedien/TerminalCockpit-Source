import Foundation
import Synchronization

/// One subscriber's queue with a fixed window (ADR 0062 point 4). While its subscriber pauses,
/// events collect here; an overflow drops them all and the next drain hands a snapshot instead.
/// A snapshot replaces whatever was queued before it.
public struct CockpitAreaMailbox<Row: CockpitAreaRow>: Sendable {
    public static var defaultWindow: Int {
        8
    }

    public let window: Int
    public private(set) var pending: [CockpitAreaEvent<Row>] = []
    /// The window overflowed or the subscriber found a gap: the next drain is a snapshot.
    public private(set) var needsSnapshot = false

    public init(window: Int = Self.defaultWindow) {
        self.window = max(window, 1)
    }

    public mutating func offer(_ event: CockpitAreaEvent<Row>) {
        if case .snapshot = event {
            pending = [event]
            needsSnapshot = false
            return
        }
        guard !needsSnapshot else { return }
        pending.append(event)
        if pending.count > window {
            pending.removeAll()
            needsSnapshot = true
        }
    }

    /// Forgets what is queued: the next drain is a snapshot.
    public mutating func requestSnapshot() {
        pending.removeAll()
        needsSnapshot = true
    }

    /// Everything queued, or the current snapshot after an overflow or a requested resync.
    public mutating func drain(current: () -> CockpitAreaSnapshot<Row>) -> [CockpitAreaEvent<Row>] {
        let events = needsSnapshot ? [.snapshot(current())] : pending
        pending.removeAll()
        needsSnapshot = false
        return events
    }
}

/// Which areas may compute: an area projects only while it has a subscriber and a Cockpit window is
/// on screen (ADR 0062 point 5). The surface reports both; the hub asks before every projection.
public struct CockpitProjectionDemand: Equatable, Sendable {
    /// A window is on screen: not minimized, not hidden, not fully covered (lease `visible`).
    public var windowVisible = false
    /// The Cockpit is the frontmost app (lease `focused`).
    public var focused = false
    public private(set) var subscribers: [CockpitArea: Int] = [:]

    public init(windowVisible: Bool = false, focused: Bool = false) {
        self.windowVisible = windowVisible
        self.focused = focused
    }

    public func allows(_ area: CockpitArea) -> Bool {
        windowVisible && isSubscribed(area)
    }

    public func isSubscribed(_ area: CockpitArea) -> Bool {
        subscribers[area, default: 0] > 0
    }

    mutating func add(_ area: CockpitArea) {
        subscribers[area, default: 0] += 1
    }

    mutating func remove(_ area: CockpitArea) {
        let count = subscribers[area, default: 0] - 1
        subscribers[area] = count > 0 ? count : nil
    }
}

/// Projection runs and skipped runs per area since launch; read off the main actor by the minute log.
public final class CockpitProjectionCounters: Sendable {
    public struct Reading: Equatable, Sendable {
        public var runs: [CockpitArea: Int] = [:]
        public var skipped: [CockpitArea: Int] = [:]

        public init(runs: [CockpitArea: Int] = [:], skipped: [CockpitArea: Int] = [:]) {
            self.runs = runs
            self.skipped = skipped
        }

        /// `projection-rates window=60s projection runs=3 skipped=5 sidebar=1/0 tiles=2/5 inbox=0/0 situation=0/0
        /// canvas=0/0 canvasHistory=0/0`:
        /// runs and skipped runs within the window, per area as runs/skipped.
        public func line(since previous: Reading, seconds: TimeInterval) -> String {
            func delta(_ table: [CockpitArea: Int], _ before: [CockpitArea: Int], _ area: CockpitArea) -> Int {
                max(table[area, default: 0] - before[area, default: 0], 0)
            }
            let areas = CockpitArea.allCases
            let runs = areas.map { delta(self.runs, previous.runs, $0) }
            let skips = areas.map { delta(skipped, previous.skipped, $0) }
            var parts = ["projection-rates window=\(Int(max(seconds, 1).rounded()))s"]
            parts.append("projection runs=\(runs.reduce(0, +)) skipped=\(skips.reduce(0, +))")
            for (index, area) in areas.enumerated() {
                parts.append("\(area.rawValue)=\(runs[index])/\(skips[index])")
            }
            return parts.joined(separator: " ")
        }
    }

    private let state = Mutex(Reading())

    public init() {}

    public func ran(_ area: CockpitArea) {
        state.withLock { $0.runs[area, default: 0] += 1 }
    }

    public func skipped(_ area: CockpitArea) {
        state.withLock { $0.skipped[area, default: 0] += 1 }
    }

    public func reading() -> Reading {
        state.withLock { $0 }
    }
}
