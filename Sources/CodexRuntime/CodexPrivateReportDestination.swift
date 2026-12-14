import Darwin
import Foundation

public enum CodexPrivateReportDestinationError: Error, Equatable, Sendable {
    case destinationExists
    case unsafeDestination
    case writeFailed
}

/// An identity-bound, exclusive destination for a sanitised JSON evidence report.
public struct CodexPrivateReportDestination: Sendable {
    public let url: URL

    private let parentIdentity: ParentIdentity

    public init(url: URL) throws {
        let parent = url.deletingLastPathComponent()
        guard url.isFileURL,
              CodexRuntimePaths.isLexicallyCanonicalAbsolutePath(url.path),
              parent.path != url.path,
              !url.lastPathComponent.isEmpty,
              !url.lastPathComponent.contains("/")
        else {
            throw CodexPrivateReportDestinationError.unsafeDestination
        }
        guard CodexRuntimePaths.canonicalExistingURL(parent)?.path == parent.path else {
            throw CodexPrivateReportDestinationError.unsafeDestination
        }
        guard !Self.pathEntryExists(url) else {
            throw CodexPrivateReportDestinationError.destinationExists
        }

        self.url = url
        parentIdentity = try Self.privateParentIdentity(parent)
    }

    public func writeJSON(_ report: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(report)
        try writeExclusively(data)
    }
}

private extension CodexPrivateReportDestination {
    struct ParentIdentity: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
    }

    func writeExclusively(_ data: Data) throws {
        let parent = url.deletingLastPathComponent()
        let parentDescriptor = parent.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard parentDescriptor >= 0 else {
            throw CodexPrivateReportDestinationError.unsafeDestination
        }
        defer { Darwin.close(parentDescriptor) }
        try Self.verify(parentDescriptor, expected: parentIdentity)

        let fileName = url.lastPathComponent
        var fileDescriptor = fileName.withCString {
            openat(parentDescriptor, $0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        }
        guard fileDescriptor >= 0 else {
            if errno == EEXIST {
                throw CodexPrivateReportDestinationError.destinationExists
            }
            throw CodexPrivateReportDestinationError.writeFailed
        }

        var removePartialFile = true
        defer {
            if fileDescriptor >= 0 {
                Darwin.close(fileDescriptor)
            }
            if removePartialFile {
                _ = fileName.withCString { unlinkat(parentDescriptor, $0, 0) }
            }
        }

        try Self.writeAll(data, to: fileDescriptor)
        try Self.syncAndClose(&fileDescriptor)
        guard fsync(parentDescriptor) == 0 else {
            throw CodexPrivateReportDestinationError.writeFailed
        }
        removePartialFile = false
    }

    static func privateParentIdentity(_ url: URL) throws -> ParentIdentity {
        var status = stat()
        guard url.path.withCString({ lstat($0, &status) }) == 0,
              status.st_mode & S_IFMT == S_IFDIR,
              status.st_uid == getuid(),
              status.st_mode & 0o777 == 0o700
        else {
            throw CodexPrivateReportDestinationError.unsafeDestination
        }
        return ParentIdentity(device: UInt64(status.st_dev), inode: UInt64(status.st_ino))
    }

    static func verify(_ descriptor: Int32, expected: ParentIdentity) throws {
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_mode & S_IFMT == S_IFDIR,
              status.st_uid == getuid(),
              status.st_mode & 0o777 == 0o700,
              UInt64(status.st_dev) == expected.device,
              UInt64(status.st_ino) == expected.inode
        else {
            throw CodexPrivateReportDestinationError.unsafeDestination
        }
    }

    static func pathEntryExists(_ url: URL) -> Bool {
        var status = stat()
        if url.path.withCString({ lstat($0, &status) }) == 0 {
            return true
        }
        return errno != ENOENT
    }

    static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(descriptor, baseAddress.advanced(by: offset), buffer.count - offset)
                if count < 0, errno == EINTR {
                    continue
                }
                guard count > 0 else {
                    throw CodexPrivateReportDestinationError.writeFailed
                }
                offset += count
            }
        }
    }

    static func syncAndClose(_ descriptor: inout Int32) throws {
        guard fsync(descriptor) == 0 else {
            throw CodexPrivateReportDestinationError.writeFailed
        }
        let closeResult = Darwin.close(descriptor)
        descriptor = -1
        guard closeResult == 0 else {
            throw CodexPrivateReportDestinationError.writeFailed
        }
    }
}
