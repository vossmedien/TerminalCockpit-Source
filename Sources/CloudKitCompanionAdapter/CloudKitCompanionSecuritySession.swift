import CompanionAPI
import CompanionSecurity
import Foundation
import Synchronization

/// Lazy, fail-closed composition: no Keychain or Cloud access during factory construction.
/// Each actual operation uses existing confirmed local authority; records never select a peer.
public final class CloudKitCompanionSecuritySession: Sendable {
    private let session: CompanionSecuritySession
    private let cached = Mutex<CompanionSecuritySession.Channel?>(nil)
    private let restrictHistoryToPair: Bool

    public init(session: CompanionSecuritySession) {
        self.session = session
        restrictHistoryToPair = false
    }

    private init(session: CompanionSecuritySession, confirmed channel: CompanionSecuritySession.Channel) {
        self.session = session
        restrictHistoryToPair = true
        cached.withLock { $0 = channel }
    }

    /// Inert Mac storage composition; disk and Keychain operations remain explicit off-actor calls.
    public static var standardMac: CloudKitCompanionSecuritySession? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let root = support.appending(path: "Terminal Cockpit/CompanionSecurity", directoryHint: .isDirectory)
        let keychain = CompanionDeviceKeychain()
        let secrets = CachedCompanionDeviceSecretStore(wrapping: keychain)
        return .init(session: .init(
            secrets: secrets, marker: .init(url: root.appending(path: "installation.marker")),
            store: CompanionPairRegistryStore(url: root.appending(path: "pair-registry.plist")), role: .mac,
            namespaceIsEmpty: { try keychain.isNamespaceEmpty() },
        ))
    }

    /// Both local confirmations must already exist for this exact displayed transcript.
    public func confirmedPair(_ expected: CompanionPairingController.PendingConfirmation) throws
        -> CloudKitCompanionSecuritySession {
        try session.withConfirmedChannel(expected) { channel in
            CloudKitCompanionSecuritySession(session: session, confirmed: channel)
        }
    }

    /// Explicit pairing UI entry; no key or registry access until a user starts/imports an offer.
    public func makePairingFlow() -> CompanionPairingFlow {
        session.makePairingFlow()
    }

    public var protection: CloudKitCompanionProtection {
        CloudKitCompanionProtection(
            seal: { [self] data, context in
                let channel = try activeChannel()
                return try codec(channel).protection.seal(data, context)
            },
            open: { [self] packet, context in
                let request = context.kind == CompanionItemKind.command.rawValue
                    || context.kind == CompanionItemKind.voiceRequest.rawValue
                let channel = try request || restrictHistoryToPair
                    ? activeChannel() : session.channel(requiresActive: false)
                return try codec(channel).protection.open(packet, context)
            },
            validateMutation: { [self] in
                let channel = try activeChannel()
                let direction: CompanionSecureDirection = channel.role == .mac ? .macToPhone : .phoneToMac
                let grant = try channel.authority.grant(pairID: channel.pairID, direction: direction)
                try channel.authority.validate(grant)
            },
        )
    }

    public func authorize(_ authentication: CompanionPayloadAuthentication) throws {
        let channel = try activeChannel()
        let direction: CompanionSecureDirection = channel.role == .mac ? .phoneToMac : .macToPhone
        let grant = try channel.authority.grant(pairID: channel.pairID, direction: direction)
        guard authentication.requestID != nil,
              authentication.pairID == grant.peer.pairID, authentication.epoch == grant.peer.epoch,
              authentication.senderID == grant.peer.senderID, authentication.recipientID == grant.peer.recipientID,
              authentication.authorityGeneration == grant.generation else {
            throw CompanionPairingFailure.revoked
        }
        try channel.authority.validate(grant)
    }

    /// Explicit app pairing composition only; construction/reads never publish a Keychain capability.
    /// The existing bootstrap lock serializes publication with revoke/re-pair and NSE final reads.
    public func publishNotificationReadCapability(write: @Sendable (Data) throws -> Void) throws {
        let channel = try activeChannel()
        guard channel.role == .phone else { throw CompanionSecurityFailure.wrongPeer }
        try session.withPairingAuthority { authority in
            try authority.publishNotificationReadCapability(pairID: channel.pairID, write: write)
        }
    }

    /// Exact UI-confirmed pair and cached generation are rechecked inside the publication lock.
    public func publishNotificationReadCapability(
        expected: CompanionPairingController.PendingConfirmation, write: @Sendable (Data) throws -> Void,
    ) throws {
        try session.withConfirmedChannel(expected) { channel in
            guard channel.role == .phone else { throw CompanionSecurityFailure.wrongPeer }
            if restrictHistoryToPair {
                let bound = try activeChannel()
                guard bound.pairID == channel.pairID else { throw CompanionPairingFailure.revoked }
            }
            try channel.authority.publishNotificationReadCapability(pairID: channel.pairID, write: write)
        }
    }

    public func requireActiveChannel() throws {
        let channel = try activeChannel()
        let direction: CompanionSecureDirection = channel.role == .mac ? .macToPhone : .phoneToMac
        let grant = try channel.authority.grant(pairID: channel.pairID, direction: direction)
        try channel.authority.validate(grant)
    }

    public func revoke() throws {
        if let bound = cached.withLock({ $0 }) {
            try session.withPairingAuthority { authority in
                _ = try bound.authority.snapshot()
                try authority.revoke(pairID: bound.pairID)
            }
        } else {
            try session.revoke()
        }
    }

    public static var unavailableProtection: CloudKitCompanionProtection {
        .init(
            seal: { _, _ in throw CompanionPairingFailure.pairingRequired },
            open: { _, _ in throw CompanionPairingFailure.pairingRequired },
        )
    }

    /// Once bound, writes and requests never silently follow a successor pair or generation.
    /// Explicit pairing composition constructs a new environment after successful confirmation.
    private func activeChannel() throws -> CompanionSecuritySession.Channel {
        try cached.withLock { value in
            let channel = try value ?? session.channel()
            _ = try channel.authority.snapshot()
            value = channel
            return channel
        }
    }

    private func codec(_ channel: CompanionSecuritySession.Channel) -> CloudKitCompanionSecureCodec {
        .init(
            authority: channel.authority, pairID: channel.pairID, role: channel.role,
            restrictHistoryToPair: restrictHistoryToPair,
        )
    }
}

/// Short-TTL cache for confirmed Keychain slot reads so repeated seal/open/validate calls do not
/// trigger `SecItemCopyMatching_ios` bursts while keeping writes, removals and periodic re-checks fail-closed.
final class CachedCompanionDeviceSecretStore: CompanionDeviceSecretStoring {
    private let base: any CompanionDeviceSecretStoring
    private let ttl: TimeInterval
    private let now: @Sendable () -> Date
    private let cache = Mutex<[CompanionDeviceSecretSlot: (data: Data?, readAt: Date)]>([:])

    init(
        wrapping base: any CompanionDeviceSecretStoring,
        ttl: TimeInterval = 60,
        now: @escaping @Sendable () -> Date = Date.init,
    ) {
        self.base = base
        self.ttl = ttl
        self.now = now
    }

    func read(_ slot: CompanionDeviceSecretSlot) throws -> Data? {
        let current = now()
        if let entry = cache.withLock({ $0[slot] }),
           current >= entry.readAt, current.timeIntervalSince(entry.readAt) < ttl {
            return entry.data
        }
        let value = try base.read(slot)
        cache.withLock { $0[slot] = (value, current) }
        return value
    }

    func insert(_ data: Data, in slot: CompanionDeviceSecretSlot) throws {
        try base.insert(data, in: slot)
        let current = now()
        cache.withLock { $0[slot] = (data, current) }
    }

    func remove(_ slot: CompanionDeviceSecretSlot) throws {
        cache.withLock { _ = $0.removeValue(forKey: slot) }
        try base.remove(slot)
    }
}
