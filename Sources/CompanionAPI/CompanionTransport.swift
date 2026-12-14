import Foundation

/// New and deleted items in one zone since the last change token.
public struct CompanionChanges: Sendable {
    public let items: [CompanionEnvelope]
    public let deletedRecordNames: [String]
    /// Opaque; persist it and pass it back to receive only later changes.
    public let token: Data?

    public init(items: [CompanionEnvelope], deletedRecordNames: [String], token: Data?) {
        self.items = items
        self.deletedRecordNames = deletedRecordNames
        self.token = token
    }
}

/// What an inventory read found: the whole zone (`isComplete`, token absent or expired) or only the
/// changes since the token. Items carry no payload (`CompanionTransport.storedItems`).
public struct CompanionInventoryChanges: Sendable {
    public let items: [CompanionEnvelope]
    public let deletedRecordNames: [String]
    public let token: Data?
    public let isComplete: Bool

    public init(items: [CompanionEnvelope], deletedRecordNames: [String], token: Data?, isComplete: Bool) {
        self.items = items
        self.deletedRecordNames = deletedRecordNames
        self.token = token
        self.isComplete = isComplete
    }
}

/// How a device learns about changes in a zone it reads.
public enum CompanionSubscription: Sendable, Equatable {
    /// Visible push with generic text; the iPhone's service extension replaces it locally.
    case alert(CompanionZone)
    /// Content-available push for background refresh. The iPhone takes `.silent(.receipts)` for the
    /// receipts of its commands (TC#59): a few writes per command, unlike the state zone's.
    case silent(CompanionZone)

    public var zone: CompanionZone {
        switch self {
        case let .alert(zone), let .silent(zone): zone
        }
    }

    /// Subscriptions earlier versions registered; removed when preparing.
    ///
    /// Only the iPhone subscribes to the alerts zone, and it no longer takes the state zone's silent
    /// push: some 270 state saves an hour spent the few background pushes iOS grants an app, so the
    /// silent push of a question closed on the Mac was throttled too and its notification stayed
    /// (audit 30.09.2026). The phone reads the state zone with every alerts push and while open.
    ///
    /// The companion spike (Spikes/CompanionProbe) left two subscriptions in the same container: a
    /// visible "Cockpit-Probe · Neue Probe vom Mac" alert on the alerts zone that rang with every real
    /// alert (05.10.2026) and a silent one on the phone zone. The Mac retires both with its own.
    public var retiredIDs: [String] {
        switch self {
        case let .alert(zone):
            ["companion.alert.\(zone.rawValue)"] + (zone == .alerts ? [Self.silent(.state).id] : [])
                + (zone == .alerts ? Self.spikeIDs : [])
        case let .silent(zone): zone == .phone ? Self.spikeIDs : []
        }
    }

    static let spikeIDs = ["probe-mac-pings", "probe-phone-commands"]

    public var id: String {
        switch self {
        // "created": only a new record rings; the earlier zone-wide one also rang on removals.
        case let .alert(zone): "companion.alert.created.\(zone.rawValue)"
        case let .silent(zone): "companion.silent.\(zone.rawValue)"
        }
    }
}

/// The port both apps use; CloudKit is the only production implementation (ADR 0022).
public protocol CompanionTransport: Sendable {
    func isAccountAvailable() async -> Bool
    /// Creates the zones and subscriptions; safe to repeat.
    func prepare(subscriptions: [CompanionSubscription]) async throws
    /// Writes items, replacing any earlier version with the same record name.
    func save(_ items: [CompanionEnvelope]) async throws
    func delete(recordNames: [String], in zone: CompanionZone) async throws
    func changes(in zone: CompanionZone, since token: Data?) async throws -> CompanionChanges
    /// Every record now in a zone this device writes, with name, kind and time but without opening
    /// its content: a device cannot open what it sealed for its peer. For finding leftovers only.
    func storedItems(in zone: CompanionZone) async throws -> [CompanionEnvelope]
    /// `storedItems` as a delta: only what changed since `token`, so the sweep does not re-read a zone's
    /// whole history (every deletion included) each time. Unusable tokens give the whole zone again.
    func inventory(in zone: CompanionZone, since token: Data?) async throws -> CompanionInventoryChanges
    /// Removes every zone this device owns, with all mirrored content.
    func removeZones(_ zones: [CompanionZone]) async throws
}

public extension CompanionTransport {
    func storedItems(in zone: CompanionZone) async throws -> [CompanionEnvelope] {
        try await changes(in: zone, since: nil).items
    }

    func inventory(in zone: CompanionZone, since _: Data?) async throws -> CompanionInventoryChanges {
        try await CompanionInventoryChanges(
            items: storedItems(in: zone), deletedRecordNames: [], token: nil, isComplete: true,
        )
    }
}

/// Optional current-record authority. This reads only the requested alert names, not a zone snapshot.
/// Every name has exactly one current item or a confirmed unknownItem deletion; other errors throw.
/// An empty result never establishes authority over record names outside the requested set.
public protocol CompanionAlertSnapshotReading: CompanionTransport {
    func currentAlerts(knownRecordNames: Set<String>) async throws -> CompanionChanges
}

public enum CompanionAlertSnapshotError: Error {
    case invalidRecordNames
    case incomplete

    public static let maximumRecordNames = 2048
}
