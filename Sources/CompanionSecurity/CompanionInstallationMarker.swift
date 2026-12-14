import Foundation

public protocol CompanionInstallationMarking: Sendable {
    func read() throws -> UUID?
    func invalidate() throws
}

/// A no-backup sandbox marker. Reading never recreates it or adopts surviving Keychain identity.
public struct CompanionInstallationMarker: CompanionInstallationMarking {
    private let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// Serializes the complete marker/namespace/identity bootstrap, including other processes.
    /// The marker's own add-only write uses a separate lock; an interrupted secret write stays visible.
    public func withExclusiveBootstrap<Result>(_ operation: () throws -> Result) throws -> Result {
        try CompanionSecurityFile.withExclusiveLock(url.appendingPathExtension("bootstrap"), operation)
    }

    public func read() throws -> UUID? {
        guard let data = try CompanionSecurityFile.read(url, limit: 16) else { return nil }
        guard data.count == 16, try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
        else { throw CompanionPairingFailure.installationMismatch }
        var reader = CompanionCanonicalReader(bytes: data)
        return try reader.uuid()
    }

    /// Explicit fresh installation only. Root must reconcile old Keychain state through re-pairing.
    /// This never accepts an old installation ID as an argument.
    public func createFresh() throws -> UUID {
        try CompanionSecurityFile.withExclusiveLock(url) {
            guard try read() == nil else { throw CompanionPairingFailure.installationMismatch }
            var writer = CompanionCanonicalWriter()
            writer.uuid(UUID())
            try CompanionSecurityFile.write(writer.bytes, to: url, limit: 16)
            guard let identity = try read() else { throw CompanionPairingFailure.storageFailure }
            return identity
        }
    }

    public func invalidate() throws {
        try CompanionSecurityFile.remove(url)
    }
}
