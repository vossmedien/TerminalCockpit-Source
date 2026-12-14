import Foundation

/// Resolves a complete existing binding or explicitly persists a fresh marker before its identity secret.
/// No repair, rotation, registry mutation, rollback or adoption of surviving Keychain contents.
public struct CompanionFreshInstallation: Sendable {
    private let marker: CompanionInstallationMarker
    private let secrets: any CompanionDeviceSecretStoring
    private let secretNamespaceIsEmpty: (@Sendable () throws -> Bool)?

    /// The optional probe must cover ALL namespace slots, including orphaned channel keys.
    /// Missing or inaccessible inventory blocks fresh creation. Existing matched bindings need no probe.
    /// The marker lock serializes bootstrap across processes; composition also serializes namespace writers.
    public init(
        marker: CompanionInstallationMarker, secrets: any CompanionDeviceSecretStoring,
        secretNamespaceIsEmpty: (@Sendable () throws -> Bool)? = nil,
    ) {
        self.marker = marker
        self.secrets = secrets
        self.secretNamespaceIsEmpty = secretNamespaceIsEmpty
    }

    public func prepare() throws -> UUID {
        try marker.withExclusiveBootstrap { try prepareLocked() }
    }

    private func prepareLocked() throws -> UUID {
        let marked = try marker.read()
        let stored = try CompanionDeviceIdentity.read(from: secrets)
        if let marked, marked == stored {
            return marked
        }
        guard marked == nil, stored == nil, try secrets.read(.agreementPrivateKey) == nil,
              let secretNamespaceIsEmpty, try secretNamespaceIsEmpty() else {
            throw CompanionPairingFailure.installationMismatch
        }
        // createFresh owns random generation and canonical encoding, with an atomic marker lock/write.
        let created = try marker.createFresh()
        // Any interruption leaves this marker intact: the next prepare fails closed if its secret is missing.
        guard try marker.read() == created, try CompanionDeviceIdentity.read(from: secrets) == nil,
              try secrets.read(.agreementPrivateKey) == nil, try secretNamespaceIsEmpty() else {
            throw CompanionPairingFailure.installationMismatch
        }
        _ = try CompanionDeviceIdentity.create(installationID: created, in: secrets)
        guard try marker.read() == created, try CompanionDeviceIdentity.read(from: secrets) == created else {
            throw CompanionPairingFailure.installationMismatch
        }
        return created
    }
}
