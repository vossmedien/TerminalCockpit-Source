import CloudKitCompanionAdapter
import CompanionAPI
import CompanionSecurity
import Foundation
import Synchronization

/// Only the trusted NSE's incoming capability uses the existing AppGroup Keychain group.
/// Identity/agreement/outgoing remain private. No secret is ever written into shared files.
enum CompanionSecureEnvironment {
    private static let accessGroup = "group.de.exampleorg.TerminalCockpit.Companion"
    private static let root: URL? = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: accessGroup,
    )?.appending(path: "CompanionSecurity", directoryHint: .isDirectory)

    private static let session = makeSession()
    private static let adopted = Mutex<CloudKitCompanionSecuritySession?>(nil)

    private static func makeSession() -> CloudKitCompanionSecuritySession? {
        guard let root else { return nil }
        let secrets = CompanionDeviceKeychain()
        return .init(session: .init(
            secrets: secrets, marker: .init(url: root.appending(path: "installation.marker")),
            store: CompanionPairRegistryStore(url: root.appending(path: "pair-registry.plist")), role: .phone,
            namespaceIsEmpty: { try secrets.isNamespaceEmpty() },
        ))
    }

    static func makePairingFlow() throws -> CompanionPairingFlow {
        guard let fresh = makeSession() else { throw CompanionPairingFailure.pairingRequired }
        return fresh.makePairingFlow()
    }

    /// Explicit iPhone recovery for a local pairing namespace whose Mac no longer holds the pair.
    /// Removes only this phone's private companion security state; mirrored chat remains untouched.
    static func resetPairing() throws {
        guard let root else { throw CompanionPairingFailure.storageFailure }
        try CompanionDeviceKeychain().removeAll()
        for name in ["installation.marker", "pair-registry.plist"] {
            try? FileManager.default.removeItem(at: root.appending(path: name))
        }
        for name in ["installation.marker.bootstrap.lock", "installation.marker.lock", "pair-registry.plist.lock"] {
            try? FileManager.default.removeItem(at: root.appending(path: name))
        }
    }

    /// TCPPAIR2 (ADR 0036): the same fail-closed session, messages over the CloudKit pairing zone.
    static func makePairingFlowV2() throws -> CompanionPairingFlowV2 {
        try CompanionPairingFlowV2(makePairingFlow())
    }

    static func pairingChannel() -> any CompanionPairingChannel {
        CloudKitCompanionPairingChannel()
    }

    struct ConfirmedConnection: Sendable {
        fileprivate let session: CloudKitCompanionSecuritySession

        func validate() throws {
            try session.requireActiveChannel()
        }

        var transport: CloudKitCompanionTransport {
            .init(protection: session.protection)
        }
    }

    /// Called only after both explicit confirmations of the exact displayed native pending pair.
    static func confirmedConnection(
        _ expected: CompanionPairingController.PendingConfirmation,
    ) throws -> ConfirmedConnection {
        guard let fresh = makeSession() else { throw CompanionPairingFailure.pairingRequired }
        let bound = try fresh.confirmedPair(expected)
        try bound.publishNotificationReadCapability(expected: expected) { bytes in
            try CompanionDeviceKeychain().publishNotificationReadCapability(bytes, accessGroup: accessGroup)
        }
        try bound.requireActiveChannel()
        return ConfirmedConnection(session: bound)
    }

    /// No await between the current binding check and object-graph adoption.
    static func adopt(_ connection: ConfirmedConnection) throws {
        try connection.validate()
        adopted.withLock { $0 = connection.session }
    }

    private static var currentSession: CloudKitCompanionSecuritySession? {
        adopted.withLock { $0 } ?? session
    }

    /// Whether a confirmed pair exists now; one keychain read, for the connection status only.
    static func hasActivePair() -> Bool {
        (try? currentSession?.requireActiveChannel()) != nil
    }

    static func transport() -> CloudKitCompanionTransport {
        .init(protection: currentSession?.protection ?? CloudKitCompanionSecuritySession.unavailableProtection)
    }

    /// Root invokes after explicit confirmed pairing, not bootstrap, decode or NSE fetch.
    static func publishNotificationReadCapability() throws {
        guard let session else { throw CompanionPairingFailure.pairingRequired }
        try session.publishNotificationReadCapability { bytes in
            try CompanionDeviceKeychain().publishNotificationReadCapability(bytes, accessGroup: accessGroup)
        }
    }

    struct NotificationRead: Sendable {
        let transport: CloudKitCompanionTransport
        private let capability: CompanionNotificationReadCapability

        fileprivate init(_ capability: CompanionNotificationReadCapability) {
            self.capability = capability
            transport = .init(protection: CloudKitCompanionSecureCodec.notificationProtection(capability: capability))
        }

        func validate() throws {
            try capability.validate()
        }

        /// After preceding awaits, hold the shared bootstrap lock through the actual synchronous effect.
        func withCurrent<Result>(_ operation: () throws -> Result) throws -> Result {
            try capability.withCurrent(operation)
        }
    }

    /// Capture one current pair/generation before fetch; callers retain this read through claim/delivery.
    static func notificationRead() throws -> NotificationRead {
        guard let root else { throw CompanionPairingFailure.pairingRequired }
        return try .init(.init(
            marker: .init(url: root.appending(path: "installation.marker")),
            store: CompanionPairRegistryStore(url: root.appending(path: "pair-registry.plist")),
            read: { try CompanionDeviceKeychain().notificationReadCapability(accessGroup: accessGroup) },
        ))
    }

    /// Compatibility for readers; final notification effects must retain notificationRead instead.
    static func notificationTransport() throws -> CloudKitCompanionTransport {
        try notificationRead().transport
    }

    @MainActor
    static func voiceSynchronization() -> CloudKitVoiceConversationSync {
        .init(protection: currentSession?.protection ?? CloudKitCompanionSecuritySession.unavailableProtection)
    }
}
