import Foundation

/// The time the session facts are computed for (`CockpitSessionFactsStore`). Their five time windows
/// (90 s snapshot cutoff, 90 s native display freshness, 90 s goal observation, 120 s background work,
/// 60 min OpenCode episode) decide through `within`, which also records the next instant the answer
/// flips. A stored value is then exactly what a computation at any instant before that would yield.
enum CockpitFactsClock {
    /// What one computation found out about time and volatility. Read by its owner after the
    /// computation; a task spawned inside it may still note into it, which changes nothing.
    final class Reading: @unchecked Sendable {
        let now: Date
        private let lock = NSLock()
        private var earliest: Date?
        private var isVolatile = false

        init(now: Date) {
            self.now = now
        }

        /// The first instant after `now` at which a window this computation read flips.
        var validUntil: Date? {
            lock.withLock { earliest }
        }

        /// A live terminal screen was read: nothing signals its next change.
        var volatile: Bool {
            lock.withLock { isVolatile }
        }

        func note(_ boundary: Date) {
            lock.withLock { earliest = min(earliest ?? boundary, boundary) }
        }

        func markVolatile() {
            lock.withLock { isVolatile = true }
        }
    }

    @TaskLocal static var reading: Reading?

    /// The computation's time while one runs, else the wall clock.
    static var now: Date {
        reading?.now ?? Date()
    }

    /// Runs `body` as one facts computation at `now`.
    static func measure<Value>(at now: Date, _ body: () -> Value) -> (value: Value, reading: Reading) {
        let reading = Reading(now: now)
        let value = $reading.withValue(reading) { body() }
        return (value, reading)
    }

    /// `now` lies at most `window` after `timestamp` (`closed` includes the end) and, unless
    /// `includesFuture`, not before it. A computation in progress records when this answer flips:
    /// a timestamp in the future flips at itself, an open window at its end, an ended one never again.
    static func within(
        _ window: TimeInterval, of timestamp: Date, now: Date, includesFuture: Bool = true, closed: Bool = true,
    ) -> Bool {
        let age = now.timeIntervalSince(timestamp)
        let begun = includesFuture || age >= 0
        let inside = closed ? age <= window : age < window
        if let reading {
            if !begun {
                reading.note(timestamp)
            } else if inside, window.isFinite {
                // At the end itself a closed window still holds; flipping one instant early only
                // recomputes, it never serves a value the window no longer allows.
                reading.note(timestamp.addingTimeInterval(window))
            }
        }
        return begun && inside
    }

    /// A live screen fallback was read: the computation must not be stored.
    static func markVolatile() {
        reading?.markVolatile()
    }
}

/// Inputs of the session facts that observation does not see: plain statics and `@ObservationIgnored`
/// fields bump this at their declaration (`didSet`), so every writer counts. A new input to the facts
/// needs tracking, a bump here or `CockpitFactsClock.within`; `CockpitSessionFactsStore` checks them.
@MainActor
enum CockpitSessionFactsInputs {
    private(set) static var untrackedRevision = 0

    /// Also wakes the per-session rows: only the store's key sees this revision, and a key change alone
    /// reached them with the next loop read (TC#79 review).
    static func changed() {
        untrackedRevision &+= 1
        CockpitSessionRows.inputsChanged()
    }

    /// For `didSet` of an Equatable input: an equal write changes nothing.
    static func changed<Value: Equatable>(_ old: Value, _ new: Value) {
        if old != new {
            changed()
        }
    }
}
