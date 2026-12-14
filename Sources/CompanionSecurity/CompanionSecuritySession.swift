import Foundation

/// Composes existing installation/registry/key ports. Reading never repairs or creates identity.
/// All namespace-writing composition uses the same installation bootstrap lock, including revoke.
public struct CompanionSecuritySession: Sendable {
    public struct Channel: Sendable {
        public let authority: CompanionChannelAuthority
        public let pairID: UUID
        public let role: CompanionPairingKeys.Role
    }

    private let secrets: any CompanionDeviceSecretStoring
    private let marker: CompanionInstallationMarker
    private let store: any CompanionPairRegistryStoring
    private let role: CompanionPairingKeys.Role
    private let namespaceIsEmpty: @Sendable () throws -> Bool

    public init(
        secrets: any CompanionDeviceSecretStoring, marker: CompanionInstallationMarker,
        store: any CompanionPairRegistryStoring, role: CompanionPairingKeys.Role,
        namespaceIsEmpty: @escaping @Sendable () throws -> Bool,
    ) {
        self.secrets = secrets
        self.marker = marker
        self.store = store
        self.role = role
        self.namespaceIsEmpty = namespaceIsEmpty
    }

    /// Only an explicit fresh-pairing entry point calls this; constructors and normal sync never do.
    @discardableResult
    public func prepareFreshInstallation() throws -> UUID {
        try CompanionFreshInstallation(
            marker: marker, secrets: secrets, secretNamespaceIsEmpty: namespaceIsEmpty,
        ).prepare()
    }

    public func withPairingAuthority<Result>(_ operation: (CompanionChannelAuthority) throws -> Result) throws
        -> Result {
        try marker.withExclusiveBootstrap { try operation(readAuthority()) }
    }

    public func channel(requiresActive: Bool = true) throws -> Channel {
        try marker.withExclusiveBootstrap {
            let authority = try readAuthority()
            let pairs = try authority.snapshot().pairs.filter {
                $0.localRole == role.rawValue && $0.localConfirmed && $0.peerConfirmed
            }
            let active = pairs.filter { $0.status == .active }
            // Multiple active peers need an explicit future pairing selection, never implicit routing.
            guard active.count <= 1 else { throw CompanionPairingFailure.pairingRequired }
            if let pair = active.first {
                return Channel(authority: authority, pairID: pair.pairID, role: role)
            }
            guard !requiresActive, let retained = pairs.first(where: { $0.status == .revoked }) else {
                throw CompanionPairingFailure.pairingRequired
            }
            return Channel(authority: authority, pairID: retained.pairID, role: role)
        }
    }

    /// Explicit confirmed-pair composition. Selection and the supplied effect share the bootstrap lock.
    public func withConfirmedChannel<Result>(
        _ expected: CompanionPairingController.PendingConfirmation,
        operation: (Channel) throws -> Result,
    ) throws -> Result {
        try marker.withExclusiveBootstrap {
            let authority = try readAuthority()
            let registry = try authority.snapshot()
            let active = registry.pairs.filter { $0.status == .active }
            guard active.count == 1, let pair = active.first,
                  pair.pairID == expected.pairID, pair.transcriptDigest == expected.transcriptDigest,
                  pair.localRole == role.rawValue, pair.localConfirmed, pair.peerConfirmed else {
                throw CompanionPairingFailure.confirmationMismatch
            }
            let channel = Channel(authority: authority, pairID: pair.pairID, role: role)
            let direction: CompanionSecureDirection = role == .mac ? .macToPhone : .phoneToMac
            try authority.validate(authority.grant(pairID: pair.pairID, direction: direction))
            return try operation(channel)
        }
    }

    public func revoke() throws {
        try marker.withExclusiveBootstrap {
            let authority = try readAuthority()
            let pairs = try authority.snapshot().pairs.filter { $0.localRole == role.rawValue && $0.status == .active }
            for pair in pairs {
                try authority.revoke(pairID: pair.pairID)
            }
        }
    }

    /// Factory is inert. Only beginMac/acceptMacOffer explicitly prepare local identity and keys.
    public func makePairingFlow() -> CompanionPairingFlow {
        .init(session: self, role: role, identity: { try pairingIdentity() })
    }

    private func pairingIdentity() throws -> CompanionPairingFlow.Identity {
        let installationID = try prepareFreshInstallation()
        return try marker.withExclusiveBootstrap {
            let authority = try readAuthority()
            guard try !authority.snapshot().pairs.contains(where: { $0.status == .active }) else {
                throw CompanionPairingFailure.pairingRequired
            }
            let key = try CompanionDeviceIdentity.createAgreementKey(in: secrets)
            guard try marker.read() == installationID,
                  try CompanionDeviceIdentity.read(from: secrets) == installationID else {
                throw CompanionPairingFailure.installationMismatch
            }
            return .init(installationID: installationID, key: key)
        }
    }

    private func readAuthority() throws -> CompanionChannelAuthority {
        try CompanionChannelAuthority(store: store, secrets: secrets, marker: marker)
    }
}
