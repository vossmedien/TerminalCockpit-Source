import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation
import ReleaseChannelFeature

/// Projections over every session for the region bodies (sidebar, activity, canvas), computed once
/// per change of what they read instead of in every body evaluation: layout and geometry passes
/// re-ran the whole session inventory without any state change (sample of build 1603: the root body
/// ~15 % of the main thread, the facts most of it). Valid while
/// - no observable value the computation read changed (`withObservationTracking`),
/// - the explicit `Key` (view state and plain statics that are not observable) is unchanged, and
/// - it is younger than `maximumAge`, for the time windows the facts apply (90 s snapshots,
///   current background work) and inputs neither tracking nor the key see.
/// The body reads `revision`, so a change of a tracked input still re-renders it on a hit, at most
/// once per `minimumRenderInterval`: the first change at once, a burst's later ones together at its
/// end. Only the body uses this; loop decisions read the exact `CockpitSessionFactsStore` directly.
@MainActor
@Observable
final class CockpitPresentationFactsMemo {
    struct Key: Equatable {
        let windowID: UUID
        let goalRevision: Int
        let tiles: WorkspaceTileCollection
        let restoring: Set<SessionID>
        let goallessFinished: [SessionID: CockpitGoallessFinish.Entry]
        let goalObservations: [CockpitNativeGoalObservation.Observation]
    }

    private struct Entry {
        /// A `Key` for the root and activity facts; the canvas memos use their own key types.
        let key: Any
        /// The value of the last `facts` call, e.g. a `CockpitRootFacts`.
        let facts: Any
        let computedAt: Date
        /// Wall time of the computation: a refresh dates its value by the time that passed since.
        let computedWall: Date
        let staleness: ObservationStaleness
        /// Recomputes the value under new tracking; true when it differs from `facts`.
        let refresh: @MainActor () -> Bool
    }

    static let shared = CockpitPresentationFactsMemo(
        minimumRenderInterval: .milliseconds(2000),
        maximumAge: 3,
    )
    /// The worker activity listing (`CockpitActivityFacts`), read by its own environment modifier.
    static let activity = CockpitPresentationFactsMemo(
        minimumRenderInterval: .milliseconds(2000),
        maximumAge: 5,
    )
    static let maximumAge: TimeInterval = 1
    /// The history feed of a window the hub does not serve (`canvasHistory`): its untracked inputs are
    /// keyed (native history revision) or minutes ahead (link renewal).
    static let canvasHistory = CockpitPresentationFactsMemo(maximumAge: 5)

    /// Tracked inputs change in bursts (activity, links, journal records of many tiles); every change
    /// re-rendered the root and recomputed its facts (sample of build 1615: the facts ~12 % of the main
    /// thread at rest). A body evaluated for another reason still recomputes stale facts at once.
    /// 1.5 s instead of 0.5 s: with 49 sessions the refreshes alone cost ~36 ms/s (1711 sample).
    let minimumRenderInterval: Duration
    /// `maximumAge` unless a memo's untracked inputs allow longer.
    let entryAge: TimeInterval

    init(
        minimumRenderInterval: Duration = .milliseconds(1500),
        maximumAge: TimeInterval = CockpitPresentationFactsMemo.maximumAge,
    ) {
        self.minimumRenderInterval = minimumRenderInterval
        entryAge = maximumAge
    }

    /// Bumped when a tracked input changed; reading it makes the body depend on all of them.
    private(set) var revision = 0
    @ObservationIgnored private var entry: Entry?
    @ObservationIgnored private let generations = ObservationGeneration()
    @ObservationIgnored private let trackingReset = ObservationTrackingReset()
    @ObservationIgnored private(set) var computations = 0
    @ObservationIgnored var lastActivityFacts: CockpitActivityFacts?
    @ObservationIgnored private var lastRender: ContinuousClock.Instant?
    @ObservationIgnored private var renderScheduled = false

    var retainedObservationCount: Int {
        generations.retainedCount
    }

    func facts<K: Equatable, Value: Equatable>(
        key: K, now: Date = Date(), compute: @escaping () -> Value,
    ) -> Value {
        _ = revision
        if let entry, entry.key as? K == key, !entry.staleness.isStale,
           now.timeIntervalSince(entry.computedAt) < entryAge, now >= entry.computedAt,
           let facts = entry.facts as? Value {
            return facts
        }
        return track(key: key, now: now, previous: nil, compute: compute)
    }

    /// Computes under observation tracking. With `previous`, an equal result keeps the previous
    /// instance so readers can compare it by identity.
    private func track<Value: Equatable>(
        key: some Equatable, now: Date, previous: Value?, compute: @escaping () -> Value,
    ) -> Value {
        let staleness = ObservationStaleness(generations)
        trackingReset.revision &+= 1
        let computed = withObservationTracking {
            _ = trackingReset.revision
            return compute()
        } onChange: { [self] in
            guard staleness.isCurrent else { return }
            staleness.mark()
            Task { @MainActor in self.inputChanged(staleness) }
        }
        computations += 1
        let facts = previous.flatMap { $0 == computed ? $0 : nil } ?? computed
        // A refresh is dated by its own time (on the caller's clock), so the body read it triggers
        // is served from the memo instead of computing the facts a second time.
        let wall = Date()
        entry = Entry(
            key: key, facts: facts, computedAt: now, computedWall: wall, staleness: staleness,
            refresh: { [self] in
                let refreshedAt = now.addingTimeInterval(Date().timeIntervalSince(wall))
                return track(key: key, now: refreshedAt, previous: facts, compute: compute) != facts
            },
        )
        return facts
    }

    /// Only the current entry's change re-renders; a replaced entry's tracking fires into nothing.
    private func inputChanged(_ staleness: ObservationStaleness) {
        guard entry?.staleness === staleness, !renderScheduled else { return }
        let interacting = CockpitInteractionQuiet.isInteracting()
        guard interacting || lastRender.map({ ContinuousClock.now < $0 + minimumRenderInterval }) == true else {
            return render()
        }
        let due = (lastRender ?? .now) + minimumRenderInterval
        renderScheduled = true
        Task { @MainActor in
            try? await Task.sleep(until: due)
            // Status changes wait for a pause in scrolling: each re-render of the root re-merges the
            // environment of the whole window (ADR 0046).
            await CockpitInteractionQuiet.untilQuiet()
            renderScheduled = false
            // A body evaluated meanwhile already replaced the stale entry.
            if entry?.staleness.isStale == true {
                render()
            }
        }
    }

    /// A changed input re-renders the root only when the facts it derives changed: the loops write
    /// observed state every few seconds, mostly to equal values (1704: root and toolbar bodies and
    /// their facts ~6 % of the main thread, each re-render re-merging the whole environment).
    private func render() {
        lastRender = .now
        if let entry, entry.refresh() == false {
            return
        }
        revision &+= 1
    }
}

/// What the sidebar derives from the whole session inventory, memoised together: the completion
/// projections re-ran in every body evaluation as well (sample of build 1612: `finishedProjectIDs`
/// and `completedWorkspaceTasks` ~8 % of the main thread). Per-session values are no part of it:
/// tiles and rows read their own `CockpitSessionRowModel` (TC#79), so a status change of one session
/// does not re-render the regions.
struct CockpitRootFacts: Equatable {
    let completed: [SessionID: OrchestrationTask]
    let finished: Set<ProjectID>
}

/// The worker activity every chip and list shows, memoised apart from `CockpitRootFacts`: its entries
/// carry event times of running work and change far more often than the sidebar's projections.
struct CockpitActivityFacts: Equatable {
    /// The same array instance while memoised, so the environment compares it by identity.
    let activityEntries: [WorkerActivity.Entry]
    let projectNames: [ProjectID: String]

    /// The previous instances of unchanged lists: each environment reader then compares them by
    /// identity instead of element by element after every recompute (sample of build 1615:
    /// `WorkerActivityContext ==` ~5 % of the main thread at rest).
    func reusingUnchangedLists(of previous: CockpitActivityFacts?) -> CockpitActivityFacts {
        guard let previous else { return self }
        return .init(
            activityEntries: activityEntries == previous.activityEntries ? previous.activityEntries : activityEntries,
            projectNames: projectNames == previous.projectNames ? previous.projectNames : projectNames,
        )
    }
}

extension CockpitRootView {
    func rootFacts() -> CockpitRootFacts {
        let facts = sessionPresentationFacts()
        let goals = completionGoals() // once for both projections
        let completed = completedWorkspaceTasks(goals: goals)
        return .init(
            completed: completed,
            finished: finishedProjectIDs(statuses: facts.statuses, completed: completed, goals: goals),
        )
    }

    func activityFacts() -> CockpitActivityFacts {
        let facts = sessionPresentationFacts()
        return .init(
            activityEntries: workerActivityEntries(statuses: facts.statuses, background: facts.background),
            projectNames: Dictionary(projectController.listedProjects.map { ($0.id, $0.name) }) { first, _ in first },
        )
    }

    /// The sidebar's projections (`CockpitPresentationFactsMemo`); loop code calls
    /// `sessionPresentationFacts()` and the projections directly.
    func memoizedRootFacts() -> CockpitRootFacts {
        // One shared memo serves only the primary window: another window has its own question center
        // and view state, and sharing an entry would show one window's facts in the other.
        guard isPrimaryWindow else { return rootFacts() }
        return CockpitPresentationFactsMemo.shared.facts(key: presentationMemoKey) { rootFacts() }
    }

    /// The worker activity listing, in its own memo (`CockpitPresentationFactsMemo.activity`).
    func memoizedActivityFacts() -> CockpitActivityFacts {
        guard isPrimaryWindow else { return activityFacts() }
        let memo = CockpitPresentationFactsMemo.activity
        return memo.facts(key: presentationMemoKey) {
            let facts = activityFacts().reusingUnchangedLists(of: memo.lastActivityFacts)
            memo.lastActivityFacts = facts
            return facts
        }
    }

    var presentationMemoKey: CockpitPresentationFactsMemo.Key {
        .init(
            windowID: currentWindowID,
            goalRevision: sessionGoalUIRevision, tiles: workspaceTiles, restoring: CockpitRestoreInFlight.sessions,
            goallessFinished: CockpitGoallessFinish.entries, goalObservations: CockpitNativeGoalObservation.latestGoals,
        )
    }

    /// The rows a region hands its subtree (TC#79). The window that serves the facts store reads the
    /// shared rows, which follow the store, or with area subscriptions the tiles area's rows (ADR 0062);
    /// another window looks up freshly computed facts. The view state of the store's key goes along: a
    /// changed goal revision makes the rows read again.
    func sessionRowLookup() -> CockpitSessionRowLookup {
        guard usesSessionFactsStore else { return .facts(sessionPresentationFacts()) }
        if CockpitProjectionAreas.serves(self) {
            // The tiles area's rows: they read through the hub, which projects only for a visible window.
            return CockpitProjectionTiles.shared.lookup(for: self)
        }
        let rows = CockpitSessionRows.shared
        let view = CockpitSessionRows.ViewState(
            windowID: currentWindowID, goalRevision: sessionGoalUIRevision, tiles: workspaceTiles,
        )
        rows.follow(.shared, view: view) { [self] in sessionPresentationFacts() }
        if !rows.hasFacts {
            // The first read: rows made in this body start from these facts instead of empty.
            _ = sessionPresentationFacts()
        }
        return .rows(rows)
    }
}
