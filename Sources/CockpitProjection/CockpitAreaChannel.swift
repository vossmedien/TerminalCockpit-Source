import Foundation
import Observation

/// The hub's handle of one registered area, without its row type.
@MainActor
protocol CockpitAreaChanneling: AnyObject {
    var area: CockpitArea { get }
    var isStale: Bool { get }
    var pendingWork: Task<Void, Never>? { get }
    func scheduleProjection()
    /// An unobserved input changed: the area is stale and projects on a later turn.
    func invalidate()
    @discardableResult func runIfDemanded() -> Bool
    func archived(now: Date) -> Data?
    func cancel(_ id: UUID)
    func pause(_ id: UUID)
    func resume(_ id: UUID)
    func resync(_ id: UUID)
}

/// One area inside the hub: its source, its subscribers' mailboxes and the projection that feeds it.
///
/// A tracked projection runs under `withObservationTracking`. A change of what it read marks the area
/// stale; with demand it runs again on a later main-actor turn (first change at once, later ones at
/// most once per `minimumInterval`, after a pause in scrolling). Without demand the change is only
/// noted and the tracking is not armed again: a hidden window wakes nothing until demand returns.
@MainActor
final class CockpitAreaChannel<Row: CockpitAreaRow>: CockpitAreaChanneling {
    private struct Subscriber {
        var mailbox: CockpitAreaMailbox<Row>
        var paused = false
        let deliver: @MainActor ([CockpitAreaEvent<Row>]) -> Void
    }

    let area: CockpitArea
    var project: @MainActor () -> [Row]
    let tracksInputs: Bool
    let minimumInterval: Duration
    private let archive: CockpitAreaArchive<Row>?
    private unowned let hub: CockpitProjectionHub
    private(set) var source: CockpitAreaSource<Row>
    private var subscribers: [UUID: Subscriber] = [:]
    /// Not projected in this run yet, or an input changed since the last projection.
    private(set) var isStale = true
    private var hasRun = false
    private var generation = 0
    private var lastRun: ContinuousClock.Instant?
    private(set) var pendingWork: Task<Void, Never>?

    init(
        area: CockpitArea, hub: CockpitProjectionHub, source: CockpitAreaSource<Row>,
        archive: CockpitAreaArchive<Row>?, tracksInputs: Bool, minimumInterval: Duration,
        project: @escaping @MainActor () -> [Row],
    ) {
        self.area = area
        self.hub = hub
        self.source = source
        self.archive = archive
        self.tracksInputs = tracksInputs
        self.minimumInterval = minimumInterval
        self.project = project
    }

    /// The new subscriber first gets what the area holds (a restored snapshot included), then the
    /// next projection as a delta. An area without any state projects first, so nothing shows empty.
    func subscribe(window: Int, deliver: @escaping @MainActor ([CockpitAreaEvent<Row>]) -> Void) -> UUID {
        let id = UUID()
        hub.addSubscriber(area)
        if !hasRun, !source.restored {
            runIfDemanded()
        }
        subscribers[id] = Subscriber(mailbox: .init(window: window), deliver: deliver)
        subscribers[id]?.mailbox.offer(.snapshot(source.snapshot))
        flush(id)
        if isStale {
            scheduleProjection()
        }
        return id
    }

    func cancel(_ id: UUID) {
        guard subscribers.removeValue(forKey: id) != nil else { return }
        hub.removeSubscriber(area)
    }

    func pause(_ id: UUID) {
        subscribers[id]?.paused = true
    }

    func resume(_ id: UUID) {
        subscribers[id]?.paused = false
        flush(id)
    }

    /// The subscriber found a gap: it gets the current snapshot instead of anything queued.
    func resync(_ id: UUID) {
        subscribers[id]?.mailbox.requestSnapshot()
        flush(id)
    }

    /// Projects now when the area is demanded; otherwise only marks it stale.
    @discardableResult
    func runIfDemanded() -> Bool {
        guard hub.demand.allows(area) else {
            isStale = true
            hub.counters.skipped(area)
            return false
        }
        isStale = false
        let wasRestored = source.restored
        hasRun = true
        lastRun = .now
        generation &+= 1
        let rows = tracksInputs ? tracked(generation) : project()
        hub.counters.ran(area)
        if let delta = source.publish(rows) {
            broadcast(.delta(delta))
        } else if wasRestored {
            // The restored rows are confirmed: the subscribers learn that they are current now.
            broadcast(.snapshot(source.snapshot))
        }
        return true
    }

    func invalidate() {
        isStale = true
        scheduleProjection()
    }

    func scheduleProjection() {
        guard pendingWork == nil else { return }
        let due = lastRun.map { $0 + minimumInterval }
        let untilQuiet = hub.untilQuiet
        pendingWork = Task { @MainActor [weak self] in
            if let due, due > .now {
                try? await Task.sleep(until: due)
            }
            await untilQuiet()
            guard let self else { return }
            pendingWork = nil
            if isStale {
                runIfDemanded()
            }
        }
    }

    /// Only a projection of this run counts: a restored snapshot nobody confirmed keeps its file.
    func archived(now: Date) -> Data? {
        guard hasRun, let archive else { return nil }
        return archive.encode(source.snapshot, now: now)
    }

    private func tracked(_ generation: Int) -> [Row] {
        withObservationTracking {
            project()
        } onChange: { [weak self] in
            Task { @MainActor in self?.inputChanged(generation) }
        }
    }

    /// Runs in a later turn, never in the observed value's willSet.
    private func inputChanged(_ generation: Int) {
        guard generation == self.generation else { return }
        isStale = true
        guard hub.demand.allows(area) else {
            hub.counters.skipped(area)
            return
        }
        scheduleProjection()
    }

    private func broadcast(_ event: CockpitAreaEvent<Row>) {
        for id in Array(subscribers.keys) {
            subscribers[id]?.mailbox.offer(event)
            flush(id)
        }
    }

    private func flush(_ id: UUID) {
        guard var subscriber = subscribers[id], !subscriber.paused else { return }
        let events = subscriber.mailbox.drain { source.snapshot }
        subscribers[id] = subscriber
        guard !events.isEmpty else { return }
        subscriber.deliver(events)
    }
}
