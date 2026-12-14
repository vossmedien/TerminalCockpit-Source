import Foundation

public extension ClaudeTranscript {
    /// One user record of a transcript, with its text as Claude stored it.
    struct UserRecord: Equatable, Sendable {
        public let text: String
        public let date: Date?
        public let recordID: String?
    }

    /// Where a forward scan stopped. `resumeOffset` is the start of the first line not yet read in
    /// full, so a later scan of the growing (append-only) file continues there.
    struct UserRecordScan: Equatable, Sendable {
        public let match: UserRecord?
        public let resumeOffset: UInt64
        /// The end of the lines this scan read; past `resumeOffset` when a queued prompt matched.
        var scannedThrough: UInt64 = 0

        /// Where the next scan for a record continues: a queued prompt's record follows its enqueue, so
        /// a later window must not start at the enqueue again.
        public var nextOffset: UInt64 {
            max(resumeOffset, scannedThrough)
        }
    }

    enum UserRecordPresence: Equatable, Sendable {
        case absent, present(recordID: String?), unreadable
    }

    /// Scans the whole transcript for a user record `matches` accepts. No file means no message:
    /// Claude creates its transcript with the first one. A read that makes no progress proves nothing.
    static func userRecordPresence(
        in url: URL, since: Date, matches: (String) -> Bool,
    ) -> UserRecordPresence {
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?
            .uint64Value else { return .unreadable }
        var offset: UInt64 = 0, queued = false
        while offset < size {
            let scan = firstUserRecord(in: url, from: offset, since: since, matches: matches)
            if let match = scan.match, match.recordID != nil {
                return .present(recordID: match.recordID)
            }
            // A queued prompt's record may lie in a later window.
            queued = queued || scan.match != nil
            let next = scan.nextOffset
            guard next > offset else { return queued ? .present(recordID: nil) : .unreadable }
            offset = next
        }
        return queued ? .present(recordID: nil) : .absent
    }

    /// Reads a transcript forward from `offset`, up to `maxBytes`, and stops at the first user
    /// record written at or after `since` that `matches` accepts. Only lines that name a user
    /// record are decoded. Meant for a record near the start of a long transcript, which a tail
    /// read no longer reaches.
    static func firstUserRecord(
        in url: URL, from offset: UInt64, since: Date, maxBytes: Int = 4_000_000,
        matches: (String) -> Bool,
    ) -> UserRecordScan {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return UserRecordScan(match: nil, resumeOffset: offset)
        }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = offset <= size ? offset : 0
        try? handle.seek(toOffset: start)
        let data = (try? handle.read(upToCount: maxBytes)) ?? Data()
        var lineStart = data.startIndex
        // A queued prompt matches first without a record ID; its record may follow in the same window.
        var queued: UserRecordScan?
        while let newline = data[lineStart...].firstIndex(of: 0x0A) {
            let line = data[lineStart ..< newline]
            let lineOffset = start + UInt64(lineStart - data.startIndex)
            lineStart = data.index(after: newline)
            guard let record = userRecord(line), (record.date ?? .distantPast) >= since, matches(record.text)
            else { continue }
            guard record.recordID != nil else {
                queued = queued ?? UserRecordScan(match: record, resumeOffset: lineOffset)
                continue
            }
            return UserRecordScan(match: record, resumeOffset: start + UInt64(lineStart - data.startIndex))
        }
        if var queued {
            queued.scannedThrough = start + UInt64(lineStart - data.startIndex)
            return queued
        }
        // A single line longer than the window would hold the scan in place; step past its read part.
        let consumed = lineStart == data.startIndex && data.count == maxBytes ? data.count : lineStart - data.startIndex
        return UserRecordScan(match: nil, resumeOffset: start + UInt64(consumed))
    }

    private static let userMarker = Data(#""type":"user""#.utf8)
    private static let queueMarkers = [Data(#""queue-operation""#.utf8), Data(#""queued_command""#.utf8)]

    private static func userRecord(_ line: Data) -> UserRecord? {
        if line.range(of: userMarker) == nil {
            return queuedRecord(line)
        }
        guard let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              record["type"] as? String == "user"
        else { return nil }
        let content = (record["message"] as? [String: Any])?["content"]
        let text: String? = if let body = peerBody(record["origin"]) {
            body
        } else if let string = content as? String {
            string
        } else {
            (content as? [[String: Any]])?
                .filter { $0["type"] as? String == "text" }
                .compactMap { $0["text"] as? String }
                .joined(separator: "\n")
        }
        guard let text, !text.isEmpty else { return nil }
        return UserRecord(
            text: text,
            date: (record["timestamp"] as? String).flatMap(recordDate),
            recordID: record["uuid"] as? String,
        )
    }

    /// A prompt submitted while a turn runs never becomes a user record: Claude writes a
    /// `queue-operation` `enqueue` at once and, when the turn takes it in, an attachment of type
    /// `queued_command` (PTY probe with Claude Code 2.1.304, 20.10.2026). The enqueue carries no record
    /// ID, so it proves that the text arrived but names no record.
    private static func queuedRecord(_ line: Data) -> UserRecord? {
        guard queueMarkers.contains(where: { line.range(of: $0) != nil }),
              let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
        else { return nil }
        let text: String?, recordID: String?
        switch record["type"] as? String {
        case "queue-operation" where record["operation"] as? String == "enqueue":
            text = (record["content"] as? String).map { peerEnvelopeBody($0) ?? $0 }
            recordID = nil
        case "attachment":
            let attachment = record["attachment"] as? [String: Any]
            guard attachment?["type"] as? String == "queued_command" else { return nil }
            text = peerBody(attachment?["origin"]) ?? attachment?["prompt"] as? String
            recordID = record["uuid"] as? String
        default:
            return nil
        }
        guard let text, !text.isEmpty else { return nil }
        return UserRecord(
            text: text, date: (record["timestamp"] as? String).flatMap(recordDate), recordID: recordID,
        )
    }

    /// A message over the session's own socket (ADR 0027) stores its envelope as the content and the
    /// sent words as `origin.body`: a brief sent that way is found by its words like a typed one
    /// (TC#211), so the brief recovery never sends it a second time.
    private static func peerBody(_ origin: Any?) -> String? {
        guard let origin = origin as? [String: Any], origin["kind"] as? String == "peer" else { return nil }
        return origin["body"] as? String
    }

    /// The enqueue of a peer message carries only the envelope; its body is what lies between the tags.
    private static func peerEnvelopeBody(_ content: String) -> String? {
        let close = "\n</\(ClaudePeerEnvelope.tag)>"
        guard content.hasPrefix("<\(ClaudePeerEnvelope.tag) "), content.hasSuffix(close),
              let open = content.firstIndex(of: "\n") else { return nil }
        let start = content.index(after: open), end = content.index(content.endIndex, offsetBy: -close.count)
        return start <= end ? String(content[start ..< end]) : nil
    }

    private static func recordDate(_ text: String) -> Date? {
        ClaudeTranscriptDate.parse(text, allowsWholeSeconds: true)
    }
}
