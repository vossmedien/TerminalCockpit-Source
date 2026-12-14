import CloudKit
import CompanionAPI
import Foundation
import os

/// iCloud with a fast lane beside it (ADR 0064, point 8). Every save still goes to iCloud. While a lane
/// is attached, the same sealed records travel it first, and what arrives there is handed out by the
/// next `changes` without asking iCloud. iCloud delivers the same records again later and nothing of
/// that is held back here: a reader that failed after the lane's copy still gets iCloud's. So every
/// reader sees such a record twice; that a command runs once stays with the bridge's ledger.
///
/// Each record leaves under the next number of this run and is kept in a journal before it is sent
/// (TC#57/#60). A device that (re)connects, or sees a gap in the numbers, asks from its cursor; the
/// other side answers with what followed and is still fresh. So a dropped connection costs no record
/// until iCloud brings it, and a reconnect brings only what was missed.
public final class CompanionLaneTransport: CompanionAlertSnapshotReading {
    public typealias Sink = @Sendable (String) -> Void

    struct State {
        var sink: Sink?
        var waiting: [CompanionZone: [CompanionEnvelope]] = [:]
        /// Newest record time seen from the lane or from iCloud, by zone and record name.
        var seen: [String: Date] = [:]
        /// Record names the lane carried before iCloud confirmed them, oldest first.
        var ahead: [String] = []
        /// What this device sent or will send on the next connection, numbered.
        var journal = CompanionLaneJournal()
        /// Where this device stands in the other device's lane.
        var reader = CompanionLaneReader()
        /// A question that arrived while no sink was attached; answered on attach.
        var unanswered: CompanionLaneCursor?
        /// When this device removed a record, by zone and name: a save still on its way to iCloud must
        /// not put an older version back into the journal.
        var removed: [String: Date] = [:]
        /// The last question answered and when; the same one again within a moment is not.
        var answered: (cursor: CompanionLaneCursor, at: Date)?
    }

    static let maximumRemembered = 4000
    static let maximumWaiting = 512
    private static let log = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "companion-lane")

    private let base: CloudKitCompanionTransport
    private let accepts: Set<CompanionZone>
    let freshness: TimeInterval
    let clock: @Sendable () -> Date
    /// When this lane began. A record sealed earlier stays with iCloud: after a start the memory of seen
    /// and removed records is empty, and only a replaying relay sends such a record again.
    let since: Date
    private let onArrival: @Sendable (Set<CompanionZone>) -> Void
    let state = OSAllocatedUnfairLock(initialState: State())
    private let frames: AsyncStream<String>.Continuation

    /// `accepts`: the zones this device reads. `freshness`: the lane is for what was just written; an
    /// older record, which only a replaying relay sends, stays with iCloud. `onArrival` runs off the
    /// main actor when records wait.
    public init(
        base: CloudKitCompanionTransport, accepts: Set<CompanionZone>, freshness: TimeInterval = 120,
        clock: @escaping @Sendable () -> Date = { Date() },
        onArrival: @escaping @Sendable (Set<CompanionZone>) -> Void,
    ) {
        self.base = base
        self.accepts = accepts
        self.freshness = freshness
        self.clock = clock
        since = clock()
        self.onArrival = onArrival
        let (stream, continuation) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(64))
        frames = continuation
        // Opening reads the pairing keys, so frames are opened one after another off the caller's thread.
        Task.detached(priority: .userInitiated) { [weak self] in
            for await frame in stream {
                self?.open(frame)
            }
        }
    }

    deinit {
        frames.finish()
    }

    /// Records wait that no `changes` has handed out yet.
    public var hasWaiting: Bool {
        state.withLock { !$0.waiting.isEmpty }
    }

    /// A frame from the lane; returns at once. One the relay would not have passed is not looked at.
    public func receive(_ frame: String) {
        guard frame.utf8.count <= CompanionLaneFrame.maximumFrameCharacters else { return }
        frames.yield(frame)
    }

    public func save(_ items: [CompanionEnvelope]) async throws {
        let records = try base.sealedRecords(items)
        let sent = sendAhead(records)
        try await base.save(records: records)
        // Without a lane the journal takes a record only once iCloud holds it: one the sender then calls
        // unsent and sends again under a new identity must not follow on the next connection.
        if !sent {
            keep(records)
        }
    }

    /// The lane carried this item, so the other device may have it although iCloud refused the save.
    /// A sender must then not call it unsent: sent again under a new identity it would run twice.
    public func wentAhead(_ item: CompanionEnvelope) -> Bool {
        state.withLock { $0.ahead.contains(item.recordName) }
    }

    /// What this device already holds. The lane then brings nothing older than that, whatever its
    /// sealed time says.
    public func remember(_ items: [CompanionEnvelope]) {
        state.withLock { state in
            for item in items {
                let zone = item.kind.zone
                Self.raise(&state, Self.key(zone, item.recordName), to: item.updatedAt)
                state.waiting[zone]?.removeAll { $0.recordName == item.recordName && $0.updatedAt <= item.updatedAt }
            }
            state.waiting = state.waiting.filter { !$0.value.isEmpty }
        }
    }

    public func changes(in zone: CompanionZone, since token: Data?) async throws -> CompanionChanges {
        // Without a token the caller asks for the whole zone, which only iCloud has.
        if token != nil {
            let early = take(zone)
            if !early.isEmpty {
                return CompanionChanges(items: early, deletedRecordNames: [], token: token)
            }
        }
        return try await merged(base.changes(in: zone, since: token), in: zone)
    }

    /// iCloud's changes, all of them, plus what still waits from the lane.
    func merged(_ changes: CompanionChanges, in zone: CompanionZone) -> CompanionChanges {
        let early = state.withLock { state in
            for item in changes.items {
                Self.raise(&state, Self.key(zone, item.recordName), to: item.updatedAt)
            }
            Self.forget(&state, changes.deletedRecordNames, in: zone, at: clock())
            return state.waiting.removeValue(forKey: zone) ?? []
        }
        // iCloud's answer is the newer truth: no waiting copy of a record it removed or carries itself.
        let settled = Set(changes.deletedRecordNames).union(changes.items.map(\.recordName))
        let items = changes.items + early.filter { !settled.contains($0.recordName) }
        return CompanionChanges(
            items: items.sorted { $0.updatedAt < $1.updatedAt }, deletedRecordNames: changes.deletedRecordNames,
            token: changes.token,
        )
    }

    public func isAccountAvailable() async -> Bool {
        await base.isAccountAvailable()
    }

    public func prepare(subscriptions: [CompanionSubscription]) async throws {
        try await base.prepare(subscriptions: subscriptions)
    }

    public func delete(recordNames: [String], in zone: CompanionZone) async throws {
        state.withLock { state in
            Self.forget(&state, recordNames, in: zone, at: clock())
            // A removed record must not come back with an answer to a cursor.
            state.journal.drop(Set(recordNames), inZone: zone.rawValue)
            let now = clock()
            for name in recordNames {
                state.removed["\(zone.rawValue)/\(name)"] = now
            }
            if state.removed.count > Self.maximumRemembered {
                state.removed = state.removed.filter { now.timeIntervalSince($0.value) < freshness }
            }
        }
        try await base.delete(recordNames: recordNames, in: zone)
    }

    public func storedItems(in zone: CompanionZone) async throws -> [CompanionEnvelope] {
        try await base.storedItems(in: zone)
    }

    public func inventory(in zone: CompanionZone, since token: Data?) async throws -> CompanionInventoryChanges {
        try await base.inventory(in: zone, since: token)
    }

    public func removeZones(_ zones: [CompanionZone]) async throws {
        try await base.removeZones(zones)
    }

    public func currentAlerts(knownRecordNames: Set<String>) async throws -> CompanionChanges {
        try await base.currentAlerts(knownRecordNames: knownRecordNames)
    }

    func open(_ frame: String) {
        guard let contents = CompanionLaneFrame.contents(frame) else { return }
        let now = clock()
        respond(to: contents, now: now)
        var arrived: Set<CompanionZone> = []
        var refused = 0
        let oldest = oldest(now)
        for packet in contents.packets {
            guard let zone = CompanionLaneFrame.zone(packet.zone), accepts.contains(zone),
                  let record = CompanionLaneFrame.record(packet),
                  let envelope = try? base.receivedEnvelope(record, in: record.recordID.zoneID),
                  envelope.updatedAt >= oldest else {
                refused += 1
                continue
            }
            let isNew = state.withLock { state in
                let key = Self.key(zone, envelope.recordName)
                if let seen = state.seen[key], seen >= envelope.updatedAt {
                    return false
                }
                Self.raise(&state, key, to: envelope.updatedAt)
                state.waiting[zone, default: []].append(envelope)
                if state.waiting[zone, default: []].count > Self.maximumWaiting {
                    // Nobody reads this zone right now; iCloud still carries what is dropped here.
                    state.waiting[zone]?.removeFirst()
                }
                return true
            }
            if isNew {
                arrived.insert(zone)
            }
        }
        if refused > 0 {
            Self.log.notice("lane: \(refused) packets refused; iCloud still carries them")
        }
        if !arrived.isEmpty {
            onArrival(arrived)
        }
    }

    private func take(_ zone: CompanionZone) -> [CompanionEnvelope] {
        (state.withLock { $0.waiting.removeValue(forKey: zone) } ?? []).sorted { $0.updatedAt < $1.updatedAt }
    }

    private static func key(_ zone: CompanionZone, _ recordName: String) -> String {
        "\(zone.rawValue)/\(recordName)"
    }

    /// A removed record's earlier versions do not come back over the lane.
    private static func forget(_ state: inout State, _ recordNames: [String], in zone: CompanionZone, at time: Date) {
        for name in recordNames {
            raise(&state, key(zone, name), to: time)
            state.waiting[zone]?.removeAll { $0.recordName == name && $0.updatedAt <= time }
        }
    }

    private static func raise(_ state: inout State, _ key: String, to time: Date) {
        state.seen[key] = max(state.seen[key] ?? time, time)
        if state.seen.count > maximumRemembered {
            // Oldest half out. A record that old is past `freshness` and comes from iCloud alone.
            let cut = state.seen.values.sorted()[state.seen.count / 2]
            state.seen = state.seen.filter { $0.value >= cut }
        }
    }
}
