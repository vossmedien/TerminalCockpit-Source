import Foundation

/// What became of a message sent over a session's socket, as its transcript shows it.
public enum ClaudePeerDelivery: Equatable, Sendable {
    /// The model has it: a turn started with it (idle), or it waits in the session's queue for the
    /// next tool result (busy).
    case delivered
    /// Claude Code holds it for its user's approval (a mode mismatch or an unknown mode).
    case held
    /// Nothing about it yet, or the transcript could not be read.
    case pending
    /// The transcript was read and, after the wait, shows nothing of it: the session's inbox
    /// refused it (a `crossSessionInbound: "refuse"` setting, the remote kill switch) or dropped it
    /// (rate limit, duplicate, full queue). Claude Code only tells a sender with a reply address.
    case notDelivered
}

/// Reads the records Claude Code writes for a peer message (observed in 2.1.285): the user record
/// or queued-command attachment with `origin.kind == "peer"` and our `msg_id`, the queue's enqueue
/// of our envelope, and the warning "Held peer message — … [verified pid <pid>] (peer claims name:
/// <name>)". Only the kernel-verified PID of our connection makes a held notice ours; any local
/// process can claim the name. Peer records are `isMeta`, so `ClaudeTranscript` never counts them
/// as the user's own turns, except those of the user channel (`userMessage(of:)`).
public enum ClaudePeerTranscript {
    public static func delivery(
        of envelope: ClaudePeerEnvelope, since: Date, senderPID: Int32, in data: Data,
    ) -> ClaudePeerDelivery {
        var held = false
        for record in records(in: data) {
            if messageID(of: record) == envelope.messageID {
                return .delivered
            }
            let date = (record["timestamp"] as? String).flatMap(Self.date) ?? .distantPast
            guard date >= since else { continue }
            switch record["type"] as? String {
            case "queue-operation" where record["operation"] as? String == "enqueue"
                && record["content"] as? String == envelope.content:
                return .delivered
            case "system":
                held = held || isHeldNotice(record["content"] as? String ?? "", senderPID: senderPID)
            default:
                continue
            }
        }
        return held ? .held : .pending
    }

    /// The native turn of a message the channel sent. The journal knows the socket's ID at once; Claude Code
    /// writes the record later, and in a running turn only as a queued command.
    public static func turnID(messageID: String) -> String {
        "peer:" + messageID
    }

    /// The user's own text in a record of the user channel (`ClaudeUserChannel`): the conversation's
    /// peer record in a free tile, the queued command in a running turn. Everything that reads the
    /// conversation takes it as the user's, like a typed prompt; every other peer record stays meta.
    public static func userMessage(of record: [String: Any]) -> String? {
        let attachment = record["attachment"] as? [String: Any]
        let isQueued = attachment?["type"] as? String == "queued_command"
        guard record["type"] as? String == "user" || isQueued else { return nil }
        let origin = record["origin"] as? [String: Any] ?? attachment?["origin"] as? [String: Any]
        guard origin?["kind"] as? String == "peer", ClaudeUserChannel.isUserName(origin?["name"] as? String),
              let body = origin?["body"] as? String else { return nil }
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// The session's current permission mode: the last `permission-mode` record, nil when the read
    /// part has none.
    public static func permissionMode(in data: Data) -> String? {
        records(in: data).last { $0["type"] as? String == "permission-mode" }?["permissionMode"] as? String
    }

    /// The newest part of a transcript; nil when the session has none yet.
    public static func tail(
        sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?, bytes: Int = 400_000,
    ) -> Data? {
        let url = ClaudeTranscriptStore.transcriptURL(
            sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: configurationDirectory,
        )
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > UInt64(bytes) ? size - UInt64(bytes) : 0)
        return try? handle.readToEnd()
    }

    /// Whether a peer message with `text` reached the conversation since `date` (its record or its
    /// enqueue, matched by the text's first line): a handover the socket took just before a
    /// restart is no user turn, yet it must not go out twice.
    public static func receivedPeerMessage(carrying text: String, since date: Date, in data: Data) -> Bool {
        let line = text.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) }
        let snippet = String((line ?? "").prefix(60))
        guard !snippet.isEmpty else { return false }
        return records(in: data).contains { record in
            let at = (record["timestamp"] as? String).flatMap(Self.date) ?? .distantPast
            let origin = record["origin"] as? [String: Any]
                ?? (record["attachment"] as? [String: Any])?["origin"] as? [String: Any]
            let enqueued = record["type"] as? String == "queue-operation"
                && (record["content"] as? String)?.hasPrefix("<\(ClaudePeerEnvelope.tag)") == true
            return at >= date && (origin?["kind"] as? String == "peer" || enqueued)
                && texts(of: record).contains { $0.contains(snippet) }
        }
    }

    static func texts(of record: [String: Any]) -> [String] {
        let message = record["message"] as? [String: Any]
        let blocks = (message?["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String } ?? []
        return [
            record["content"] as? String, message?["content"] as? String,
            (record["attachment"] as? [String: Any])?["prompt"] as? String,
            (record["origin"] as? [String: Any])?["body"] as? String,
        ].compactMap(\.self) + blocks
    }

    static func isHeldNotice(_ text: String, senderPID: Int32) -> Bool {
        text.hasPrefix("Held peer message") && text.contains("[verified pid \(senderPID)]")
    }

    static func messageID(of record: [String: Any]) -> String? {
        let origin = record["origin"] as? [String: Any]
            ?? (record["attachment"] as? [String: Any])?["origin"] as? [String: Any]
        guard origin?["kind"] as? String == "peer" else { return nil }
        return origin?["msg_id"] as? String
    }

    static func records(in data: Data) -> [[String: Any]] {
        data.split(separator: UInt8(ascii: "\n")).compactMap {
            try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]
        }
    }

    static func date(_ text: String) -> Date? {
        ClaudeTranscriptDate.parse(text)
    }
}

public extension ClaudePeerTranscript {
    static func containsHeldNotice(since date: Date, in data: Data) -> Bool {
        records(in: data).contains { record in
            guard record["type"] as? String == "system",
                  let at = (record["timestamp"] as? String).flatMap(Self.date), at >= date,
                  let content = record["content"] as? String else { return false }
            return content.hasPrefix("Held peer message") && content.contains("[verified pid ")
        }
    }

    static func containsHeldNotice(in url: URL, since date: Date) -> Bool {
        (try? Data(contentsOf: url)).map { containsHeldNotice(since: date, in: $0) } ?? false
    }

    static func acceptedTurnID(
        carrying text: String, since date: Date, sessionID: UUID, workingDirectory: URL,
        configurationDirectory: URL?,
    ) -> String? {
        let url = ClaudeTranscriptStore.transcriptURL(
            sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: configurationDirectory,
        )
        return (try? Data(contentsOf: url)).flatMap { acceptedTurnID(carrying: text, since: date, in: $0) }
    }

    static func acceptedTurnID(carrying text: String, since date: Date, in data: Data) -> String? {
        let line = text.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) }
        let snippet = String((line ?? "").prefix(60))
        guard !snippet.isEmpty else { return nil }
        for record in records(in: data).reversed() {
            let at = (record["timestamp"] as? String).flatMap(Self.date) ?? .distantPast
            guard at >= date, isPeerPromptRecord(record), let msgID = messageID(of: record),
                  texts(of: record).contains(where: { $0.contains(snippet) }) else { continue }
            return turnID(messageID: msgID)
        }
        return nil
    }

    static func peerMessageID(fromTurnID turnID: String) -> String? {
        let trimmed = turnID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("peer:") else { return nil }
        let msgID = String(trimmed.dropFirst("peer:".count))
        return msgID.isEmpty ? nil : msgID
    }

    /// Reads the native turn paired with a peer-channel `turnID` (`peer:<msg_id>` or peer record UUID).
    static func readNativeTurn(
        forPeerTurnID turnID: String, sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?,
        tailBytes: Int = 400_000,
    ) -> ClaudeTranscript.NativeTurn? {
        let url = ClaudeTranscriptStore.transcriptURL(
            sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: configurationDirectory,
        )
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let tailTruncated = size > UInt64(tailBytes)
        try? handle.seek(toOffset: tailTruncated ? size - UInt64(tailBytes) : 0)
        return (try? handle.readToEnd()).map {
            nativeTurn(forPeerTurnID: turnID, in: $0, tailTruncated: tailTruncated, turnOutOfReach: false)
        }
    }

    /// Projects a peer-delivered brief's turn using the same answer/completion rules as `ClaudeTranscript.nativeTurn`.
    static func nativeTurn(
        forPeerTurnID turnID: String, in data: Data, tailTruncated: Bool = false, turnOutOfReach: Bool = false,
    ) -> ClaudeTranscript.NativeTurn {
        let normalized = turnID.trimmingCharacters(in: .whitespacesAndNewlines)
        let coverage: ClaudeTranscript.NativeTurn.Coverage =
            turnOutOfReach ? .turnOutOfReach : tailTruncated ? .tailTruncated : .complete
        let missing = ClaudeTranscript.NativeTurn(
            inputRecordID: normalized, assistantRecordID: nil, assistantText: nil, status: .unknown,
            lookup: tailTruncated ? .searchLimited : .missing, endedAt: nil, excerptClipped: false, coverage: coverage,
        )
        guard !normalized.isEmpty else { return missing }
        let entries = records(in: data), peerID = peerMessageID(fromTurnID: normalized)
        guard let start = entries.lastIndex(where: { record in
            isPeerPromptRecord(record) && (peerID.map { messageID(of: record) == $0 }
                ?? (record["uuid"] as? String == normalized))
        }) else { return missing }
        return projectPeerTurn(
            inputRecordID: normalized, after: start, in: entries, coverage: coverage, turnOutOfReach: turnOutOfReach,
        )
    }

    private static func projectPeerTurn(
        inputRecordID: String, after start: Int, in entries: [[String: Any]],
        coverage: ClaudeTranscript.NativeTurn.Coverage, turnOutOfReach: Bool,
    ) -> ClaudeTranscript.NativeTurn {
        var answer = "", assistantRecordID: String?, clipped = false
        func makeTurn(_ status: ClaudeTranscript.NativeTurn.Status, endedAt: Date?) -> ClaudeTranscript.NativeTurn {
            .init(
                inputRecordID: inputRecordID, assistantRecordID: assistantRecordID,
                assistantText: answer.isEmpty ? nil : answer, status: status, lookup: .found,
                endedAt: endedAt, excerptClipped: clipped, coverage: coverage,
            )
        }
        for record in entries.dropFirst(start + 1) {
            if isInterruptingTurn(record) {
                return makeTurn(.interrupted, endedAt: nil)
            }
            let type = record["type"] as? String
            if type == "system", record["subtype"] as? String == "turn_duration" {
                return makeTurn(.completed, endedAt: (record["timestamp"] as? String).flatMap(Self.date))
            }
            guard type == "assistant" else { continue }
            let message = record["message"] as? [String: Any]
            guard record["isSynthetic"] as? Bool != true,
                  message?["model"] as? String != "<synthetic>" else { continue }
            let text = assistantText(of: message)
            appendExcerpt(text, to: &answer, clipped: &clipped)
            assistantRecordID = text != nil
                ? ((message?["id"] as? String) ?? (record["uuid"] as? String)) : assistantRecordID
            if message?["stop_reason"] as? String == "end_turn" {
                return makeTurn(.completed, endedAt: (record["timestamp"] as? String).flatMap(Self.date))
            }
        }
        return makeTurn(turnOutOfReach ? .unknown : .inProgress, endedAt: nil)
    }

    private static func isPeerPromptRecord(_ record: [String: Any]) -> Bool {
        let isQueued = (record["attachment"] as? [String: Any])?["type"] as? String == "queued_command"
        return (record["type"] as? String == "user" || isQueued) && messageID(of: record) != nil
    }

    private static func isInterruptingTurn(_ record: [String: Any]) -> Bool {
        if isPeerPromptRecord(record)
            || (record["attachment"] as? [String: Any])?["type"] as? String == "queued_command" {
            return true
        }
        guard record["type"] as? String == "user", record["isMeta"] as? Bool != true,
              let content = (record["message"] as? [String: Any])?["content"] else { return false }
        if let text = content as? String {
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return (content as? [[String: Any]])?.contains { ($0["type"] as? String) != "tool_result" } ?? false
    }

    private static func assistantText(of message: [String: Any]?) -> String? {
        guard let blocks = message?["content"] as? [[String: Any]] else { return nil }
        let parts = blocks.compactMap {
            $0["type"] as? String == "text" ? ($0["text"] as? String).flatMap { $0.isEmpty ? nil : $0 } : nil
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    private static func appendExcerpt(_ text: String?, to answer: inout String, clipped: inout Bool) {
        guard let text else { return }
        let sep = answer.isEmpty ? 0 : 1, remaining = 32000 - answer.count - sep
        guard remaining > 0 else { clipped = true; return }
        if sep == 1 {
            answer.append("\n")
        }
        answer.append(contentsOf: text.prefix(remaining))
        clipped = clipped || text.count > remaining
    }
}
