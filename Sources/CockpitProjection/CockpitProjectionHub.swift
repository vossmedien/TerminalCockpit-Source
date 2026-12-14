import Foundation

/// The in-process port between core and surface (ADR 0062): areas register their projection, the
/// surface subscribes to the areas it shows and reports whether a window is on screen. An area
/// projects only with a subscriber and a visible window; acting gates never read here.
///
/// Main-actor bound in this stage because the projections read the app's main-actor state. With
/// `cockpitd` the same contract becomes the socket framing and this type the app's client stub.
@MainActor
public final class CockpitProjectionHub {
    public let counters: CockpitProjectionCounters
    public private(set) var demand = CockpitProjectionDemand()
    /// Waits for a pause in scrolling before a scheduled projection (ADR 0046).
    let untilQuiet: @MainActor () async -> Void
    private let store: (any CockpitAreaSnapshotStoring)?
    private let now: @Sendable () -> Date
    private var channels: [CockpitArea: any CockpitAreaChanneling] = [:]

    public init(
        store: (any CockpitAreaSnapshotStoring)? = nil,
        counters: CockpitProjectionCounters = .init(),
        now: @escaping @Sendable () -> Date = { Date() },
        untilQuiet: @escaping @MainActor () async -> Void = {},
    ) {
        self.store = store
        self.counters = counters
        self.now = now
        self.untilQuiet = untilQuiet
    }

    public func isRegistered(_ area: CockpitArea) -> Bool {
        channels[area] != nil
    }

    /// Registers `area` on the first call and restores its archived snapshot; a later call replaces
    /// only the projection, so the surface can hand a fresh closure with every body. `tracksInputs`
    /// false: the area runs only on `refresh` (its owner observes the inputs itself).
    public func register<Row: CockpitAreaRow>(
        _ area: CockpitArea,
        archive: CockpitAreaArchive<Row>? = nil,
        tracksInputs: Bool = true,
        minimumInterval: Duration = .zero,
        project: @escaping @MainActor () -> [Row],
    ) {
        if let channel = channels[area] as? CockpitAreaChannel<Row> {
            channel.project = project
            return
        }
        let restored = archive.flatMap { archive in
            store?.load(area).flatMap { archive.decode($0, area: area, now: now()) }
        }
        let source = restored.map { CockpitAreaSource(restoring: $0) } ?? CockpitAreaSource<Row>(area: area)
        channels[area] = CockpitAreaChannel(
            area: area, hub: self, source: source, archive: archive, tracksInputs: tracksInputs,
            minimumInterval: minimumInterval, project: project,
        )
    }

    /// Subscribes to a registered area; nil when it is not registered with these rows.
    public func subscribe<Row: CockpitAreaRow>(
        _ area: CockpitArea,
        as _: Row.Type = Row.self,
        window: Int = CockpitAreaMailbox<Row>.defaultWindow,
        deliver: @escaping @MainActor ([CockpitAreaEvent<Row>]) -> Void,
    ) -> CockpitAreaSubscription? {
        guard let channel = channels[area] as? CockpitAreaChannel<Row> else { return nil }
        let id = channel.subscribe(window: window, deliver: deliver)
        return CockpitAreaSubscription(area: area, id: id, channel: channel)
    }

    /// The surface reports its windows (leases `visible` and `focused`). When a window comes back,
    /// every area that went stale meanwhile projects once.
    public func setWindow(visible: Bool, focused: Bool) {
        let returned = visible && !demand.windowVisible
        demand.windowVisible = visible
        demand.focused = focused
        guard returned else { return }
        for channel in channels.values where channel.isStale && demand.allows(channel.area) {
            channel.scheduleProjection()
        }
    }

    /// Projects `area` now when it is demanded; false when it was skipped or is not registered.
    @discardableResult
    public func refresh(_ area: CockpitArea) -> Bool {
        channels[area]?.runIfDemanded() ?? false
    }

    /// An input the projection does not observe changed: the area projects on a later turn.
    public func invalidate(_ area: CockpitArea) {
        guard let channel = channels[area] else { return }
        guard demand.allows(area) else {
            channel.runIfDemanded() // counts the skip and marks the area stale
            return
        }
        channel.invalidate()
    }

    public func snapshot<Row: CockpitAreaRow>(_ area: CockpitArea, as _: Row.Type = Row.self)
        -> CockpitAreaSnapshot<Row>? {
        (channels[area] as? CockpitAreaChannel<Row>)?.source.snapshot
    }

    /// Saves the last snapshot of every archived area that projected in this run (at quit).
    public func archiveAll() {
        guard let store else { return }
        let date = now()
        for channel in channels.values {
            if let data = channel.archived(now: date) {
                store.save(data, for: channel.area)
            }
        }
    }

    /// Waits until no scheduled projection is pending.
    public func settle() async {
        while let work = channels.values.lazy.compactMap(\.pendingWork).first {
            await work.value
        }
    }

    func addSubscriber(_ area: CockpitArea) {
        demand.add(area)
    }

    func removeSubscriber(_ area: CockpitArea) {
        demand.remove(area)
    }
}

/// One subscriber's handle: cancel when its region leaves the screen, pause while it cannot apply
/// (the mailbox's window bounds the backlog), resync after a gap.
@MainActor
public final class CockpitAreaSubscription {
    public let area: CockpitArea
    private let id: UUID
    private weak var channel: (any CockpitAreaChanneling)?

    init(area: CockpitArea, id: UUID, channel: any CockpitAreaChanneling) {
        self.area = area
        self.id = id
        self.channel = channel
    }

    public func cancel() {
        channel?.cancel(id)
        channel = nil
    }

    public func pause() {
        channel?.pause(id)
    }

    public func resume() {
        channel?.resume(id)
    }

    public func resync() {
        channel?.resync(id)
    }
}
