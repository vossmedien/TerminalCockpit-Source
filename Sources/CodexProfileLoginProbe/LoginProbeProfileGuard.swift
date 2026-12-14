import CodexRuntime
import Darwin
import Foundation

struct LoginProbeProfileGuard: Sendable {
    private let rootURL: URL
    private let rootIdentity: LoginProbeDirectoryIdentity

    static func captureFreshRoot(_ url: URL) throws -> Self {
        let identity = try LoginProbeDirectoryIdentity.capture(url)
        guard try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty else {
            throw LoginProbeError.profileNotFresh
        }
        try identity.validate(url)
        return Self(rootURL: url, rootIdentity: identity)
    }

    func validateRoot() throws {
        try rootIdentity.validate(rootURL)
    }

    func requireNoCredentials(in profile: CodexRuntimeProfile) throws {
        let credentials = profile.homeDirectory.appending(path: "auth.json", directoryHint: .notDirectory)
        var status = stat()
        let result = credentials.path.withCString { lstat($0, &status) }
        guard result != 0, errno == ENOENT else {
            throw LoginProbeError.preexistingCredentials
        }
    }
}

struct LoginProbeDirectoryIdentity: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64

    static func capture(_ url: URL) throws -> Self {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard CodexRuntimePaths.canonicalExistingURL(url)?.path == url.path,
              attributes[.type] as? FileAttributeType == .typeDirectory,
              attributes[.ownerAccountID] as? NSNumber == NSNumber(value: getuid()),
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber
        else {
            throw LoginProbeError.profileIdentityChanged
        }
        return Self(device: device.uint64Value, inode: inode.uint64Value)
    }

    func validate(_ url: URL) throws {
        guard try Self.capture(url) == self else {
            throw LoginProbeError.profileIdentityChanged
        }
    }
}

struct LoginProbeProfileDirectoryIdentities: Sendable {
    let home: LoginProbeDirectoryIdentity
    let logs: LoginProbeDirectoryIdentity

    static func capture(_ profile: CodexRuntimeProfile) throws -> Self {
        try Self(
            home: LoginProbeDirectoryIdentity.capture(profile.homeDirectory),
            logs: LoginProbeDirectoryIdentity.capture(profile.logDirectory),
        )
    }

    func validate(_ profile: CodexRuntimeProfile) throws {
        try home.validate(profile.homeDirectory)
        try logs.validate(profile.logDirectory)
    }
}
