import Foundation
import Observation

/// A region's replica of one area as an observable value: a reader depends on `rows`, which change
/// only when an applied event changed them. A gap makes the feed fetch a snapshot at once, so it
/// never shows a state a delta is missing from.
@MainActor
@Observable
public final class CockpitAreaFeed<Row: CockpitAreaRow> {
    public private(set) var rows: [Row] = []
    /// The rows came from the archive and no projection of this run has confirmed them yet.
    public private(set) var restored = false
    @ObservationIgnored public private(set) var sequence: UInt64?
    /// Gaps found; each one was answered by a snapshot.
    @ObservationIgnored public private(set) var gaps = 0
    @ObservationIgnored private var replica = CockpitAreaReplica<Row>()
    @ObservationIgnored private var subscription: CockpitAreaSubscription?

    public init() {}

    public var isSubscribed: Bool {
        subscription != nil
    }

    /// Subscribes once; a second call while subscribed changes nothing.
    public func start(_ hub: CockpitProjectionHub, area: CockpitArea) {
        guard subscription == nil else { return }
        subscription = hub.subscribe(area, as: Row.self) { [weak self] events in
            self?.receive(events)
        }
    }

    public func stop() {
        subscription?.cancel()
        subscription = nil
    }

    /// Applies events in order; at a gap it drops the rest and asks for a snapshot.
    public func receive(_ events: [CockpitAreaEvent<Row>]) {
        for event in events {
            guard replica.apply(event) == .applied else {
                gaps += 1
                // The snapshot arrives through `receive` again, before `resync` returns.
                subscription?.resync()
                return
            }
        }
        sequence = replica.sequence
        if rows != replica.rows {
            rows = replica.rows
        }
        if restored != replica.restored {
            restored = replica.restored
        }
    }
}
