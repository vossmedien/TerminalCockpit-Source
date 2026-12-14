import CoreDomain
import Foundation
import Observation
import OrchestrationFeature

/// `CockpitSessionPresentationFacts` computed once per change of what they read, and exact on every
/// read: an acting gate (sleep, close, limit switch, CLI restart) gets what a computation at that very
/// moment yields. There is no TTL; the 0.5 s loop copy it replaces let gates act on a turn that had
/// already begun (codex review P1 on 0b00a609). An entry serves while
/// 1. no tracked observable input changed (`withObservationTracking`; `onChange` only marks it stale),
/// 2. its `Key` is equal: owner, view state, `CockpitSessionFactsInputs.untrackedRevision` (statics and
///    `@ObservationIgnored` fields), `stateChangeCount` and the runtime fingerprint (`isRunning` and the
///    pid come from the terminal, not from observation),
/// 3. `computedAt <= now < validUntil`, the next flip of a time window (`CockpitFactsClock.within`), and
/// 4. no volatile path ran (a live terminal screen read).
/// Every read registers `revision` outside the tracked closure, so a body served from the store still
/// re-renders after an invalidation; a coalesced main-actor task bumps it.
@MainActor
@Observable
final class CockpitSessionFactsStore {
    typealias Facts = CockpitSessionPresentationFacts
    typealias Computation = (Date) -> (value: Facts, reading: CockpitFactsClock.Reading)

    struct RuntimeFingerprint: Equatable {
        let id: SessionID
        let isRunning: Bool?
        let processIdentifier: Int32?
    }

    struct Key: Equatable {
        let windowID: UUID
        let goalRevision: Int
        let tiles: WorkspaceTileCollection
        let untrackedRevision: Int
        let stateChangeCount: Int?
        let runtimes: [RuntimeFingerprint]
    }

    /// Held weakly: a later store or controller at a released one's address never matches.
    struct Owner {
        weak var runtimeStore: WorkspaceSessionRuntimeStore?
        weak var orchestration: OrchestrationController?
        let hasOrchestration: Bool

        init(runtimeStore: WorkspaceSessionRuntimeStore, orchestration: OrchestrationController?) {
            self.runtimeStore = runtimeStore
            self.orchestration = orchestration
            hasOrchestration = orchestration != nil
        }

        func matches(_ other: Self) -> Bool {
            runtimeStore != nil && runtimeStore === other.runtimeStore
                && hasOrchestration == other.hasOrchestration && orchestration === other.orchestration
        }
    }

    enum Outcome: String, CaseIterable, Sendable {
        case hit, empty, owner, key, tracked, volatile, expired, shadowMismatch
    }

    private struct Entry {
        let owner: Owner
        let key: Key
        let facts: Facts
        let computedAt: Date
        let reading: CockpitFactsClock.Reading
        let staleness: ObservationStaleness
    }

    static let shared = CockpitSessionFactsStore(rows: .shared)

    /// Bumped after a tracked input changed; every read depends on it.
    private(set) var revision = 0
    @ObservationIgnored let shadowCheck: Bool
    @ObservationIgnored private var entry: Entry?
    @ObservationIgnored private let generations = ObservationGeneration()
    @ObservationIgnored private let trackingReset = ObservationTrackingReset()
    @ObservationIgnored private var revisionPending = false
    @ObservationIgnored private var resetThisTurn = false
    @ObservationIgnored private(set) var computations = 0
    @ObservationIgnored private(set) var shadowMismatches = 0
    @ObservationIgnored var counts = CockpitSessionFactsCounts()
    /// Every computed value goes to the per-session rows the views read (TC#79); gates read here.
    @ObservationIgnored let rows: CockpitSessionRows?

    init(shadowCheck: Bool = CockpitSessionFactsShadow.isEnabled, rows: CockpitSessionRows? = nil) {
        self.shadowCheck = shadowCheck
        self.rows = rows
    }

    /// The next instant a time window of the stored facts flips, if any.
    var validUntil: Date? {
        entry?.reading.validUntil
    }

    var retainedObservationCount: Int {
        generations.retainedCount
    }

    func facts(owner: Owner, key: Key, now: Date, compute: Computation) -> Facts {
        _ = revision // outside the tracked closure: reading it there would invalidate the store itself
        let outcome = check(owner: owner, key: key, now: now)
        counts.note(outcome)
        guard outcome == .hit, let entry else {
            return track(owner: owner, key: key, now: now, compute: compute)
        }
        return shadowCheck ? verified(entry, now: now, compute: compute) : entry.facts
    }

    /// The stored facts when they may serve `now`, without computing anything.
    func validFacts(owner: Owner, key: Key, now: Date) -> Facts? {
        check(owner: owner, key: key, now: now) == .hit ? entry?.facts : nil
    }

    private func check(owner: Owner, key: Key, now: Date) -> Outcome {
        guard let entry else { return .empty }
        guard entry.owner.matches(owner) else { return .owner }
        guard entry.key == key else { return .key }
        guard !entry.staleness.isStale else { return .tracked }
        guard !entry.reading.volatile else { return .volatile }
        // A clock set back may cross a boundary before `computedAt` that the computation never saw.
        guard now >= entry.computedAt, entry.reading.validUntil.map({ now < $0 }) ?? true else { return .expired }
        return .hit
    }

    /// Computes under observation tracking. A volatile result is kept too, unserved: its registration
    /// still tells the readers of the previous entry about the next change.
    private func track(owner: Owner, key: Key, now: Date, compute: Computation) -> Facts {
        let staleness = ObservationStaleness(generations)
        endEarlierRegistrations()
        let computed = withObservationTracking {
            _ = trackingReset.revision
            return compute(now)
        } onChange: { [weak self] in
            guard staleness.isCurrent else { return }
            staleness.mark()
            Task { @MainActor in self?.publishInvalidation() }
        }
        computations += 1
        entry = Entry(
            owner: owner, key: key, facts: computed.value, computedAt: now, reading: computed.reading,
            staleness: staleness,
        )
        rows?.submit(computed.value)
        return computed.value
    }

    /// Bumps the reset pulse at most once per main-actor turn. Nested tracking hands the pulse to the
    /// enclosing reader, so a view body that computed here is evaluated again by the next bump. Facts
    /// that are not served (volatile) are computed by every reader: with a bump per computation two
    /// bodies of one SwiftUI transaction invalidated each other without end (TC#69). Registrations of
    /// this turn end with the next turn's first computation; until then they fire into nothing.
    private func endEarlierRegistrations() {
        guard !resetThisTurn else { return }
        resetThisTurn = true
        trackingReset.revision &+= 1
        Task { @MainActor [weak self] in self?.resetThisTurn = false }
    }

    private func publishInvalidation() {
        guard !revisionPending else { return }
        revisionPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            revisionPending = false
            revision &+= 1
        }
    }

    /// The shadow check: a hit is computed again; a difference names session and field in the log,
    /// serves the fresh value and drops the entry.
    private func verified(_ entry: Entry, now: Date, compute: Computation) -> Facts {
        let fresh = compute(now).value
        guard fresh != entry.facts else { return entry.facts }
        shadowMismatches += 1
        counts.note(.shadowMismatch)
        CockpitSessionFactsShadow.report(
            stored: entry.facts, fresh: fresh, age: now.timeIntervalSince(entry.computedAt),
        )
        self.entry = nil
        rows?.submit(fresh)
        return fresh
    }
}
