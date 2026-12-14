import Darwin
import Foundation

enum SpikeE2EReportWriterError: Error, Equatable {
    case destinationExists
    case unsafeDestination
    case writeFailed
}

enum SpikeE2EReportWriter {
    static func write(
        _ report: SpikeE2EReport,
        to url: URL,
        expectedParentIdentity: SpikeE2EFileIdentity,
    ) throws {
        let expectedName = "terminal-cockpit-e2e-\(report.runIdentifier.uuidString.lowercased()).json"
        let parent = url.deletingLastPathComponent()
        guard url.lastPathComponent == expectedName else { throw SpikeE2EReportWriterError.unsafeDestination }
        do {
            try SpikeE2EFileSecurity.requireCanonical(url)
        } catch {
            throw SpikeE2EReportWriterError.unsafeDestination
        }
        guard !SpikeE2EFileSecurity.pathEntryExists(url) else {
            throw SpikeE2EReportWriterError.destinationExists
        }

        let currentParentIdentity: SpikeE2EFileIdentity
        do {
            currentParentIdentity = try SpikeE2EFileSecurity.requirePrivateDirectory(parent)
        } catch {
            throw SpikeE2EReportWriterError.unsafeDestination
        }
        guard currentParentIdentity == expectedParentIdentity else {
            throw SpikeE2EReportWriterError.unsafeDestination
        }
        let data = try encoded(report)
        try writeExclusively(
            data,
            fileName: url.lastPathComponent,
            parent: parent,
            expectedParentIdentity: expectedParentIdentity,
        )
    }
}

private extension SpikeE2EReportWriter {
    static func encoded(_ report: SpikeE2EReport) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(report)
    }

    static func writeExclusively(
        _ data: Data,
        fileName: String,
        parent: URL,
        expectedParentIdentity: SpikeE2EFileIdentity,
    ) throws {
        let parentDescriptor = parent.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard parentDescriptor >= 0 else { throw SpikeE2EReportWriterError.unsafeDestination }
        defer { Darwin.close(parentDescriptor) }
        try verify(parentDescriptor, expected: expectedParentIdentity)

        var fileDescriptor = fileName.withCString {
            openat(parentDescriptor, $0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        }
        guard fileDescriptor >= 0 else {
            if errno == EEXIST {
                throw SpikeE2EReportWriterError.destinationExists
            }
            throw SpikeE2EReportWriterError.writeFailed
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

        try writeAll(data, to: fileDescriptor)
        guard fsync(fileDescriptor) == 0, Darwin.close(fileDescriptor) == 0 else {
            fileDescriptor = -1
            throw SpikeE2EReportWriterError.writeFailed
        }
        fileDescriptor = -1
        guard fsync(parentDescriptor) == 0 else { throw SpikeE2EReportWriterError.writeFailed }
        removePartialFile = false
    }

    static func verify(_ descriptor: Int32, expected: SpikeE2EFileIdentity) throws {
        var status = stat()
        guard fstat(descriptor, &status) == 0,
              status.st_uid == getuid(),
              status.st_mode & S_IFMT == S_IFDIR,
              status.st_mode & 0o777 == 0o700,
              UInt64(status.st_dev) == expected.device,
              UInt64(status.st_ino) == expected.inode
        else {
            throw SpikeE2EReportWriterError.unsafeDestination
        }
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
                guard count > 0 else { throw SpikeE2EReportWriterError.writeFailed }
                offset += count
            }
        }
    }
}
