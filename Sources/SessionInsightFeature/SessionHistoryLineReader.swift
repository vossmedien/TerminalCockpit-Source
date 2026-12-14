import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// Reads a JSONL file record by record from a byte offset, in chunks. A record longer than the
/// ceiling is skipped whole (`.oversized`), never cut; an unterminated last line is a record the CLI
/// is still writing and is left for a later read.
struct SessionHistoryLineReader {
    enum Line {
        /// The record's bytes in the reader's buffer (valid until the next `next()`) and its file offset.
        case record(Range<Int>, start: UInt64)
        case oversized
    }

    private let handle: FileHandle
    private let maximumLineBytes: Int
    private let chunkBytes: Int
    private var buffer: [UInt8] = []
    /// First unread byte in `buffer`.
    private var start = 0
    /// File offset of `buffer[0]`.
    private var base: UInt64
    private var isAtEnd = false

    /// `chunkBytes`: 1 MB for a scan; a head read that wants the first records asks for less.
    init(handle: FileHandle, offset: UInt64, maximumLineBytes: Int, chunkBytes: Int = 1 << 20) {
        self.handle = handle
        self.maximumLineBytes = maximumLineBytes
        self.chunkBytes = chunkBytes
        base = offset
        isAtEnd = (try? handle.seek(toOffset: offset)) == nil
    }

    /// The file offset after the last returned line: where a later page continues.
    var offset: UInt64 {
        base + UInt64(start)
    }

    mutating func next() -> Line? {
        var skipping = false
        while true {
            if let newline = newlineIndex() {
                let range = start ..< newline
                let lineStart = base + UInt64(start)
                start = newline + 1
                return skipping || range.count > maximumLineBytes ? .oversized : .record(range, start: lineStart)
            }
            if buffer.count - start > maximumLineBytes {
                // The record's head is dropped here; the rest up to its newline follows.
                base += UInt64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                start = 0
                skipping = true
            }
            guard refill() else { return nil }
        }
    }

    /// Runs `body` on the record's bytes, NUL-terminated in place of its newline for C string search.
    mutating func withRecord<T>(_ range: Range<Int>, _ body: (UnsafeMutableBufferPointer<UInt8>) -> T) -> T {
        buffer[range.upperBound] = 0
        defer { buffer[range.upperBound] = 0x0A }
        return buffer.withUnsafeMutableBufferPointer { bytes in
            body(UnsafeMutableBufferPointer(rebasing: bytes[range]))
        }
    }

    private func newlineIndex() -> Int? {
        buffer.withUnsafeBufferPointer { bytes in
            guard let address = bytes.baseAddress, start < bytes.count,
                  let found = memchr(address + start, 0x0A, bytes.count - start) else { return nil }
            return UnsafeRawPointer(address).distance(to: UnsafeRawPointer(found))
        }
    }

    private mutating func refill() -> Bool {
        guard !isAtEnd else { return false }
        if start > 0 {
            buffer.removeFirst(start)
            base += UInt64(start)
            start = 0
        }
        guard let chunk = try? handle.read(upToCount: chunkBytes), !chunk.isEmpty else {
            isAtEnd = true
            return false
        }
        buffer.append(contentsOf: chunk)
        return true
    }
}

/// Literal and case-insensitive. A record is decoded only when its raw bytes contain the query's
/// longest plain-ASCII run (`strcasestr`), which JSON writes unescaped.
/// Ceiling: the byte test folds ASCII only, so a match through Unicode case folding of an ASCII
/// letter (ß/SS, the Kelvin sign) is missed; a query without such a run decodes every record.
struct SessionHistoryMatcher {
    static let plain = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 !#$%()*+,-.:;=?@[]^_`{|}~")

    let query: String
    private let anchor: [CChar]?

    init(query: String) throws {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2 ... 200).contains(trimmed.count) else { throw SessionHistoryError.invalidQuery }
        self.query = trimmed
        let run = trimmed.split(whereSeparator: { !Self.plain.contains($0) }).max { $0.count < $1.count }
        anchor = run.flatMap { $0.count >= 2 ? Array(String($0).utf8CString) : nil }
    }

    func hit(
        in line: UnsafeMutableBufferPointer<UInt8>, start: UInt64, file: SessionHistoryListing.File,
        head: SessionHistoryHead,
    ) -> SessionHistoryHit? {
        guard mayMatch(line),
              let record = try? JSONSerialization.jsonObject(with: Data(buffer: UnsafeBufferPointer(line)))
              as? [String: Any],
              let message = SessionHistoryRecord.message(record, format: file.format),
              let match = message.text.range(of: query, options: .caseInsensitive) else { return nil }
        let snippet = SessionHistorySnippet(text: message.text, match: match, query: query)
        return SessionHistoryHit(
            provider: file.format, nativeID: head.nativeID, role: message.role,
            date: (record["timestamp"] as? String).flatMap(Self.date),
            workingDirectory: record["cwd"] as? String ?? head.workingDirectory, snippet: snippet.text,
            matchOffset: snippet.matchOffset, file: file.url.path, offset: start,
        )
    }

    private func mayMatch(_ line: UnsafeMutableBufferPointer<UInt8>) -> Bool {
        guard let anchor else { return true }
        guard let base = line.baseAddress else { return false }
        return anchor.withUnsafeBufferPointer { needle in
            guard let needle = needle.baseAddress else { return true }
            return strcasestr(UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self), needle) != nil
        }
    }

    private static func date(_ text: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }
}
