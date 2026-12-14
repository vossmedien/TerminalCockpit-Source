import Darwin
import Foundation

/// Commits preserve consumed identities and monotone confirmations/generation under durable CAS.
/// Implementations never report failed writes as durable.
public protocol CompanionPairRegistryStoring: Sendable {
    func read() throws -> CompanionPairRegistry?
    func commit(_ registry: CompanionPairRegistry, replacingGeneration: UInt64?) throws
}

public struct CompanionPairRegistryStore: CompanionPairRegistryStoring {
    private let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func read() throws -> CompanionPairRegistry? {
        guard let data = try CompanionSecurityFile.read(url, limit: 262_144) else { return nil }
        let registry = try PropertyListDecoder().decode(CompanionPairRegistry.self, from: data)
        try registry.validate()
        return registry
    }

    public func commit(_ registry: CompanionPairRegistry, replacingGeneration: UInt64?) throws {
        try CompanionSecurityFile.withExclusiveLock(url) {
            let previous = try read()
            guard previous?.generation == replacingGeneration else { throw CompanionPairingFailure.storageFailure }
            try registry.validateSuccessor(of: previous)
            try save(registry)
        }
    }

    private func save(_ registry: CompanionPairRegistry) throws {
        try registry.validate()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try CompanionSecurityFile.write(encoder.encode(registry), to: url, limit: 262_144)
    }
}

/// Small local private files. No symlink following, broad cleanup, UserDefaults or Cloud writes.
enum CompanionSecurityFile {
    static func directory(_ url: URL, create: Bool) throws -> Int32? {
        guard url.isFileURL, !url.lastPathComponent.isEmpty else {
            throw CompanionPairingFailure.storageFailure
        }
        let parent = url.deletingLastPathComponent()
        if create {
            try FileManager.default.createDirectory(
                at: parent.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700],
            )
            // Foundation may expose its final directory as 0755 before applying attributes.
            // Create the checked parent privately in one operation; never repair existing modes.
            guard Darwin.mkdir(parent.path, 0o700) == 0 || errno == EEXIST else {
                throw CompanionPairingFailure.storageFailure
            }
        }
        let descriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if descriptor < 0, errno == ENOENT, !create {
            return nil
        }
        guard descriptor >= 0 else { throw CompanionPairingFailure.storageFailure }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            close(descriptor)
            throw CompanionPairingFailure.storageFailure
        }
        return descriptor
    }

    static func read(_ url: URL, limit: Int) throws -> Data? {
        guard let parent = try directory(url, create: false) else { return nil }
        defer { close(parent) }
        let descriptor = openat(parent, url.lastPathComponent, O_RDONLY | O_NOFOLLOW)
        if descriptor < 0, errno == ENOENT {
            return nil
        }
        guard descriptor >= 0 else { throw CompanionPairingFailure.storageFailure }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              info.st_size >= 0, info.st_size <= limit else { throw CompanionPairingFailure.storageFailure }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR {
                continue
            }
            guard count >= 0 else { throw CompanionPairingFailure.storageFailure }
            if count == 0 {
                return data
            }
            guard count <= limit - data.count else { throw CompanionPairingFailure.storageFailure }
            data.append(contentsOf: buffer.prefix(count))
        }
    }

    static func write(_ data: Data, to url: URL, limit: Int) throws {
        guard data.count <= limit, let parent = try directory(url, create: true) else {
            throw CompanionPairingFailure.storageFailure
        }
        defer { close(parent) }
        let name = ".\(UUID().uuidString).tmp"
        let descriptor = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw CompanionPairingFailure.storageFailure }
        defer { close(descriptor); _ = unlinkat(parent, name, 0) }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(name)
        #if os(iOS)
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: temporary.path,
            )
        #endif
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = temporary
        try excluded.setResourceValues(values)
        try writeBytes(data, descriptor: descriptor)
        guard fsync(descriptor) == 0,
              renameat(parent, name, parent, url.lastPathComponent) == 0,
              fsync(parent) == 0 else { throw CompanionPairingFailure.storageFailure }
    }

    private static func writeBytes(_ data: Data, descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR {
                    continue
                }
                guard count > 0 else { throw CompanionPairingFailure.storageFailure }
                offset += count
            }
        }
    }

    static func withExclusiveLock<Result>(_ url: URL, _ operation: () throws -> Result) throws -> Result {
        guard let parent = try directory(url, create: true) else { throw CompanionPairingFailure.storageFailure }
        defer { close(parent) }
        let name = url.lastPathComponent + ".lock"
        // Separate atomic creation from opening a lock another bootstrap already created.
        // Never recreate a disappeared lock or follow a replacement symlink.
        var descriptor = openat(parent, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if descriptor < 0, errno == EEXIST {
            descriptor = openat(parent, name, O_RDWR | O_NOFOLLOW)
        }
        guard descriptor >= 0 else { throw CompanionPairingFailure.storageFailure }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0, flock(descriptor, LOCK_EX) == 0 else {
            throw CompanionPairingFailure.storageFailure
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        return try operation()
    }

    static func remove(_ url: URL) throws {
        guard let parent = try directory(url, create: false) else { return }
        defer { close(parent) }
        guard unlinkat(parent, url.lastPathComponent, 0) == 0 || errno == ENOENT,
              fsync(parent) == 0 else { throw CompanionPairingFailure.storageFailure }
    }
}
