import Darwin
import Foundation

public struct ClaudeJournalPage: Sendable {
    public let messages: [ClaudeTranscript.Message]
    public let cursor: String
    public let hasMore: Bool
    public let complete: Bool
    public let revision: String

    private struct Position: Codable {
        let inode: UInt64
        let offset: UInt64
        let size: UInt64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
    }

    /// One native JSONL record is read in pages up to this size. A larger one cannot stop the journal.
    private static let ceiling = 8 * 1024 * 1024
    /// Such a record is usually a tool payload, but images can carry an instruction beside them, so it
    /// is parsed whole up to this size. Behind it the page names the gap: a handoff never omits it silently.
    public static let wholeRecordLimit = 64 * 1024 * 1024

    /// Reads only bytes appended since the last journal cursor, using the existing transcript parser.
    public static func read(
        sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?, cursor: String?,
        wholeRecordLimit: Int = Self.wholeRecordLimit,
    ) throws -> Self {
        let url = ClaudeTranscriptStore.transcriptURL(
            sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: configurationDirectory,
        )
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ClaudeHandoffArchive.Error.missingTranscript }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size >= 0 else { throw ClaudeHandoffArchive.Error.missingTranscript }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let size = UInt64(metadata.st_size)
        let offset = try startOffset(cursor, metadata: metadata)
        try handle.seek(toOffset: offset)
        let bytes = try chunk(handle, offset: offset, size: size)
        let boundary = bytes.lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
        let committed = Data(bytes.prefix(boundary))
        try validate(committed, sessionID: sessionID)
        var messages = ClaudeTranscript.parse(committed, revision: "\(size)").messages
        var next = offset + UInt64(boundary)
        var partialTail = next < size && UInt64(bytes.count) + offset >= size
        if boundary == 0, bytes.count > ceiling {
            let after = try endOfRecord(handle)
            next = after ?? next
            partialTail = after == nil
            if let after {
                let record = (start: offset, end: after)
                messages = try wholeRecord(record, handle, sessionID: sessionID, limit: wholeRecordLimit)
            }
        }
        let hasMore = next < size && !partialTail
        let encoded = try JSONEncoder().encode(Position(
            inode: metadata.st_ino, offset: next, size: size,
            modifiedSeconds: metadata.st_mtimespec.tv_sec, modifiedNanoseconds: metadata.st_mtimespec.tv_nsec,
        )).base64EncodedString()
        return Self(
            messages: messages, cursor: encoded, hasMore: hasMore,
            complete: !hasMore && !partialTail,
            revision: "\(metadata.st_ino):\(size):\(metadata.st_mtimespec.tv_sec):\(metadata.st_mtimespec.tv_nsec)",
        )
    }

    /// Where the cursor left off, unless the file it read was replaced or rewritten in place.
    private static func startOffset(_ cursor: String?, metadata: stat) throws -> UInt64 {
        let size = UInt64(metadata.st_size)
        return try position(cursor).flatMap { position -> UInt64? in
            let rewritten = position.size == size && (position.modifiedSeconds != metadata.st_mtimespec.tv_sec
                || position.modifiedNanoseconds != metadata.st_mtimespec.tv_nsec)
            return position.inode == metadata.st_ino && position.offset <= size && !rewritten ? position.offset : nil
        } ?? 0
    }

    private static func chunk(_ handle: FileHandle, offset: UInt64, size: UInt64) throws -> Data {
        var bytes = Data()
        while offset + UInt64(bytes.count) < size {
            let remaining = min(256 * 1024, Int(size - offset - UInt64(bytes.count)))
            guard let next = try handle.read(upToCount: remaining), !next.isEmpty else { break }
            bytes.append(next)
            if bytes.count >= 256 * 1024, bytes.contains(0x0A) {
                break
            }
            if bytes.count > ceiling {
                break
            }
        }
        return bytes
    }

    private static func wholeRecord(
        _ record: (start: UInt64, end: UInt64), _ handle: FileHandle, sessionID: UUID, limit: Int,
    ) throws -> [ClaudeTranscript.Message] {
        let length = record.end - record.start
        guard length <= UInt64(limit) else {
            let megabytes = length / (1024 * 1024)
            let gap = "[Verlaufseintrag mit \(megabytes) MiB nicht gelesen; seine Anweisung kann hier fehlen.]"
            return [.init(role: .user, text: gap, date: nil)]
        }
        try handle.seek(toOffset: record.start)
        let bytes = try handle.read(upToCount: Int(length)) ?? Data()
        try validate(bytes, sessionID: sessionID)
        return ClaudeTranscript.parse(bytes, revision: "\(record.end)").messages
    }

    /// The offset behind the record the handle stands in; nil while that record is still being written.
    private static func endOfRecord(_ handle: FileHandle) throws -> UInt64? {
        while let next = try handle.read(upToCount: 256 * 1024), !next.isEmpty {
            if let newline = next.firstIndex(of: 0x0A) {
                return try handle.offset() - UInt64(next.distance(from: newline, to: next.endIndex)) + 1
            }
        }
        return nil
    }

    private static func position(_ encoded: String?) throws -> Position? {
        guard let encoded else { return nil }
        guard let bytes = Data(base64Encoded: encoded),
              let position = try? JSONDecoder().decode(Position.self, from: bytes) else {
            throw ClaudeJournalReadError.invalidCursor
        }
        return position
    }

    private static func validate(_ bytes: Data, sessionID: UUID) throws {
        for line in bytes.split(separator: 0x0A) {
            guard let record = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                throw ClaudeJournalReadError.invalidRecord
            }
            if let id = (record["sessionId"] ?? record["sessionID"]) as? String,
               id.lowercased() != sessionID.uuidString.lowercased() {
                throw ClaudeHandoffArchive.Error.wrongSession
            }
        }
    }
}

public enum ClaudeJournalReadError: Error, LocalizedError {
    case invalidCursor, invalidRecord

    public var errorDescription: String? {
        switch self {
        case .invalidCursor: "Der gespeicherte Claude-Journalcursor ist ungültig."
        case .invalidRecord: "Der native Claude-Verlauf enthält einen beschädigten Datensatz."
        }
    }
}
