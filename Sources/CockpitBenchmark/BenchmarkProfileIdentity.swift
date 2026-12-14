import CodexRuntime
import Darwin
import Foundation

struct BenchmarkProfileIdentity: Equatable, Sendable {
    let root: BenchmarkDirectoryIdentity
    let home: BenchmarkDirectoryIdentity
    let logs: BenchmarkDirectoryIdentity
    let credentials: CodexCredentialsFileMetadata
    private let credentialsFile: BenchmarkCredentialsFileSnapshot

    static func capture(options: BenchmarkOptions, profile: CodexRuntimeProfile) throws -> Self {
        guard profile.homeDirectory == options.profileRoot.appending(path: "home", directoryHint: .isDirectory),
              profile.logDirectory == options.profileRoot.appending(path: "logs", directoryHint: .isDirectory)
        else {
            throw BenchmarkPreflightError.unsafeProfile
        }
        let credentials = try profile.requirePrivateCredentials()
        let credentialsURL = profile.homeDirectory.appending(path: "auth.json")
        let credentialsFile = try BenchmarkCredentialsFileSnapshot.capture(
            credentialsURL,
            expected: credentials,
        )
        guard try profile.requirePrivateCredentials() == credentials else {
            throw BenchmarkPreflightError.unsafeProfile
        }
        return try Self(
            root: BenchmarkDirectoryIdentity.capture(options.profileRoot),
            home: BenchmarkDirectoryIdentity.capture(profile.homeDirectory),
            logs: BenchmarkDirectoryIdentity.capture(profile.logDirectory),
            credentials: credentials,
            credentialsFile: credentialsFile,
        )
    }
}

private extension BenchmarkCredentialsFileSnapshot {
    static func capture(
        _ url: URL,
        expected: CodexCredentialsFileMetadata,
    ) throws -> Self {
        let descriptor = url.path.withCString {
            Darwin.open($0, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard descriptor >= 0 else { throw BenchmarkPreflightError.unsafeProfile }
        defer { Darwin.close(descriptor) }
        return try capture(descriptor, expected: expected)
    }
}

private struct BenchmarkCredentialsFileSnapshot: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let owner: uid_t
    let permissions: Int
    let linkCount: UInt64
    let size: Int64
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64
    let statusChangeSeconds: Int64
    let statusChangeNanoseconds: Int64

    static func capture(
        _ descriptor: Int32,
        expected: CodexCredentialsFileMetadata,
    ) throws -> Self {
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_mode & S_IFMT == S_IFREG
        else {
            throw BenchmarkPreflightError.unsafeProfile
        }
        let snapshot = Self(
            device: UInt64(status.st_dev),
            inode: UInt64(status.st_ino),
            owner: status.st_uid,
            permissions: Int(status.st_mode & 0o777),
            linkCount: UInt64(status.st_nlink),
            size: status.st_size,
            modificationSeconds: Int64(status.st_mtimespec.tv_sec),
            modificationNanoseconds: Int64(status.st_mtimespec.tv_nsec),
            statusChangeSeconds: Int64(status.st_ctimespec.tv_sec),
            statusChangeNanoseconds: Int64(status.st_ctimespec.tv_nsec),
        )
        guard snapshot.device == expected.deviceID,
              snapshot.inode == expected.fileID,
              snapshot.owner == expected.ownerID,
              snapshot.permissions == expected.permissions,
              snapshot.linkCount == expected.linkCount
        else {
            throw BenchmarkPreflightError.unsafeProfile
        }
        return snapshot
    }
}

struct BenchmarkDirectoryIdentity: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let owner: uid_t
    let permissions: Int

    static func capture(_ url: URL) throws -> Self {
        guard url.isFileURL,
              CodexRuntimePaths.isLexicallyCanonicalAbsolutePath(url.path),
              CodexRuntimePaths.canonicalExistingURL(url)?.path == url.path
        else {
            throw BenchmarkPreflightError.unsafeProfile
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let owner = attributes[.ownerAccountID] as? NSNumber,
              let permissions = attributes[.posixPermissions] as? NSNumber,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              owner.uint32Value == getuid(),
              permissions.intValue == 0o700
        else {
            throw BenchmarkPreflightError.unsafeProfile
        }
        return Self(
            device: device.uint64Value,
            inode: inode.uint64Value,
            owner: owner.uint32Value,
            permissions: permissions.intValue,
        )
    }
}
