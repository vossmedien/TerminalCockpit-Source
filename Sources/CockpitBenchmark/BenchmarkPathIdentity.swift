import CodexRuntime
import Darwin
import Foundation

struct BenchmarkOwnedDirectoryIdentity: Equatable, Sendable {
    let canonicalURL: URL
    let device: UInt64
    let inode: UInt64
    let owner: uid_t
    let permissions: Int

    static func capture(_ url: URL) throws -> Self {
        guard url.isFileURL,
              CodexRuntimePaths.isLexicallyCanonicalAbsolutePath(url.path),
              CodexRuntimePaths.canonicalExistingURL(url)?.path == url.path
        else {
            throw BenchmarkPreflightError.unsafePath
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let owner = attributes[.ownerAccountID] as? NSNumber,
              let permissions = attributes[.posixPermissions] as? NSNumber,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              owner.uint32Value == getuid(),
              permissions.intValue & 0o022 == 0
        else {
            throw BenchmarkPreflightError.unsafePath
        }
        return Self(
            canonicalURL: url,
            device: device.uint64Value,
            inode: inode.uint64Value,
            owner: owner.uint32Value,
            permissions: permissions.intValue,
        )
    }
}

enum BenchmarkPathValidator {
    static func validate(_ options: BenchmarkOptions) throws {
        try requireCanonicalExisting(options.codexURL)
        try requireCanonicalExisting(options.profileRoot)
        try requireCanonicalExisting(options.workingDirectory)
        try requireCanonicalExisting(options.sourceRoot)
        let outputParent = options.outputURL.deletingLastPathComponent()
        try requireCanonicalExisting(outputParent)
        guard ![options.profileRoot, options.workingDirectory, options.sourceRoot]
            .contains(where: { contains($0, options.outputURL) })
        else {
            throw BenchmarkPreflightError.pathOverlap
        }
    }
}

private extension BenchmarkPathValidator {
    static func requireCanonicalExisting(_ url: URL) throws {
        guard url.isFileURL,
              CodexRuntimePaths.isLexicallyCanonicalAbsolutePath(url.path),
              CodexRuntimePaths.canonicalExistingURL(url)?.path == url.path
        else {
            throw BenchmarkPreflightError.unsafePath
        }
    }

    static func contains(_ root: URL, _ candidate: URL) -> Bool {
        candidate.path == root.path || candidate.path.hasPrefix(root.path + "/")
    }
}
