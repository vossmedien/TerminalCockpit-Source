import CodexAPI
import CoreDomain
import Foundation

/// Compatibility for retained backends without thread/items/list. The profile's native thread
/// metadata names the file, its header must name the thread, and the file must lie in one of the
/// Cockpit's account homes (deliberately not only the history home; see `accountHomes`). Records over 16 MB fail
/// explicitly; they are never silently skipped.
enum NativeChatRolloutHistory {
    /// `otherHomes`: Codex writes a rollout into the login home that created the thread, so a
    /// thread whose history moved with an account switch can live in an earlier Cockpit account home.
    static func read(
        file: URL, home: URL, threadID: String, cursor: CodexVisibleHistoryCursor?, otherHomes: [URL] = [],
    ) throws -> CodexVisibleHistoryPage {
        let source = file.standardizedFileURL.resolvingSymlinksInPath()
        let roots = pages.roots(for: [home] + otherHomes) { homes in
            homes.flatMap { home in
                ["sessions", "archived_sessions"].map {
                    home.appending(path: $0, directoryHint: .isDirectory).resolvingSymlinksInPath().path + "/"
                }
            }
        }
        guard roots.contains(where: source.path.hasPrefix), source.pathExtension == "jsonl",
              cursor == nil || cursor?.reader == .rollout else { throw CodexVisibleHistoryError.unavailable }
        let key = NativeChatRolloutPageCache.key(path: source.path, threadID: threadID, cursor: cursor)
        let stamp = NativeChatRolloutPageCache.stamp(source)
        if let stamp, let page = pages.page(key, stamp: stamp) {
            return page
        }
        let page = try uncachedRead(source, threadID: threadID, cursor: cursor)
        // Stored only when the file kept its stamp throughout the read.
        if let stamp, NativeChatRolloutPageCache.stamp(source) == stamp {
            pages.store(page, key: key, stamp: stamp)
        }
        return page
    }

    static let pages = NativeChatRolloutPageCache()

    private static func uncachedRead(
        _ source: URL, threadID: String, cursor: CodexVisibleHistoryCursor?,
    ) throws -> CodexVisibleHistoryPage {
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        try verifyHeader(handle, threadID: threadID)
        let size = try handle.seekToEnd()
        let end = cursor.flatMap { UInt64($0.value) } ?? size
        guard end <= size, cursor == nil || String(end) == cursor?.value else {
            throw CodexVisibleHistoryError.invalidPagination
        }
        let (data, offset) = try completePage(handle, endingAt: end)
        let nextEvent = try end < size ? event(at: end, in: handle) : nil
        // Also after a malformed line or cancellation: the lines parsed so far count against the budget.
        defer { lines.finishRead(path: source.path, start: offset) }
        let entries = try messages(in: data, offset: offset, nextEvent: nextEvent, path: source.path)
        return .init(entries: entries, nextCursor: offset > 0 ? .init(reader: .rollout, value: String(offset)) : nil)
    }

    private static func verifyHeader(_ handle: FileHandle, threadID: String) throws {
        var data = Data()
        while data.count < 1024 * 1024 {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: 4096), !chunk.isEmpty else { break }
            data.append(chunk)
            if let newline = data.firstIndex(of: 0x0A) {
                let object = try JSONSerialization.jsonObject(with: Data(data[..<newline])) as? [String: Any]
                guard object?["type"] as? String == "session_meta",
                      (object?["payload"] as? [String: Any])?["id"] as? String == threadID
                else { throw CodexVisibleHistoryError.unavailable }
                return
            }
        }
        throw CodexVisibleHistoryError.unavailable
    }

    private static func completePage(_ handle: FileHandle, endingAt end: UInt64) throws -> (Data, UInt64) {
        var bytes = 1024 * 1024
        while bytes <= 16 * 1024 * 1024 {
            try Task.checkCancellation()
            let start = end > UInt64(bytes) ? end - UInt64(bytes) : 0
            try handle.seek(toOffset: start)
            var data = try handle.read(upToCount: Int(end - start)) ?? Data()
            var offset = start
            if start > 0 {
                guard let boundary = data.firstIndex(of: 0x0A), boundary + 1 < data.count else {
                    bytes *= 2; continue
                }
                offset += UInt64(boundary + 1)
                data = Data(data[(boundary + 1)...])
            }
            // A currently written final record is not committed message evidence.
            if data.last != 0x0A {
                if let boundary = data.lastIndex(of: 0x0A) {
                    data = Data(data[...boundary])
                } else {
                    data = Data()
                }
            }
            return (data, offset)
        }
        // One record beyond the window is a tool payload, not a visible message (31.10.2026: it stopped a
        // switch outright). The page ends empty in front of it, and the history goes on before it.
        return try (Data(), recordStart(handle, endingAt: end))
    }

    private static func recordStart(_ handle: FileHandle, endingAt end: UInt64) throws -> UInt64 {
        var upper = end > 0 ? end - 1 : 0
        while upper > 0 {
            try Task.checkCancellation()
            let start = upper > 1024 * 1024 ? upper - 1024 * 1024 : 0
            try handle.seek(toOffset: start)
            let data = try handle.read(upToCount: Int(upper - start)) ?? Data()
            if let newline = data.lastIndex(of: 0x0A) {
                return start + UInt64(data.distance(from: data.startIndex, to: newline)) + 1
            }
            upper = start
        }
        return 0
    }

    /// The first record of the newer page may confirm the final user message of this page.
    private static func event(at offset: UInt64, in handle: FileHandle) throws -> [String: Any] {
        try handle.seek(toOffset: offset)
        var line = Data()
        while line.count <= 16 * 1024 * 1024 {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: 4096), !chunk.isEmpty else {
                throw CodexVisibleHistoryError.invalidPagination
            }
            if let newline = chunk.firstIndex(of: 0x0A) {
                line.append(chunk[..<newline])
                guard let event = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    throw CodexVisibleHistoryError.invalidPagination
                }
                return event
            }
            line.append(chunk)
        }
        return [:]
    }

    /// What one rollout line means for the visible history; parsed once per line (`lines`).
    enum Line {
        case message(CodexVisibleMessage, recordedAt: Date?)
        /// A native `user_message` event, which confirms the user message before it.
        case userInput(String)
        case other
    }

    /// The pages of a running thread's rollout overlap from poll to poll; only new lines are parsed.
    static let lines = AppendedLineMemo<Line>(byteBudget: 64_000_000)

    private static func messages(
        in data: Data, offset: UInt64, nextEvent: [String: Any]?, path: String,
    ) throws -> [CodexVisibleHistoryEntry] {
        var entries: [CodexVisibleHistoryEntry] = []
        var pendingUser: (message: CodexVisibleMessage, recordedAt: Date?)?
        var position = offset
        try data.withUnsafeBytes { raw in
            for line in raw.split(separator: 0x0A, omittingEmptySubsequences: false) {
                defer { position += UInt64(line.count + 1) }
                try Task.checkCancellation()
                guard !line.isEmpty else { continue }
                let bytes = UnsafeRawBufferPointer(rebasing: line)
                let parsed = try lines.value(path: path, position: position, bytes: bytes) {
                    try Self.line($0, at: position)
                }
                if let pending = pendingUser {
                    if case let .userInput(text) = parsed, text == pending.message.text {
                        entries.append(.init(message: pending.message, recordedAt: pending.recordedAt))
                    }
                    pendingUser = nil
                }
                guard case let .message(message, date) = parsed else { continue }
                if message.role == .user {
                    // The rollout also records bootstrap and runtime instructions as `user` messages.
                    // Only a matching native user_message event proves that this came from the chat.
                    pendingUser = (message, date)
                } else {
                    entries.append(.init(message: message, recordedAt: date))
                }
            }
        }
        if let pendingUser, let nextEvent, confirmsUserInput(nextEvent, text: pendingUser.message.text) {
            entries.append(.init(message: pendingUser.message, recordedAt: pendingUser.recordedAt))
        }
        return entries
    }

    private static func line(_ data: Data, at position: UInt64) throws -> Line {
        guard let event = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CodexVisibleHistoryError.invalidPagination
        }
        if let message = visibleMessage(event, offset: position) {
            let date = (event["timestamp"] as? String).flatMap {
                RFC3339Timestamp.date($0, fractional: true, wholeSeconds: true)
            }
            return .message(message, recordedAt: date)
        }
        guard event["type"] as? String == "event_msg", let payload = event["payload"] as? [String: Any],
              payload["type"] as? String == "user_message", let text = payload["message"] as? String
        else { return .other }
        return .userInput(text)
    }

    private static func confirmsUserInput(_ event: [String: Any], text: String) -> Bool {
        guard event["type"] as? String == "event_msg",
              let payload = event["payload"] as? [String: Any],
              payload["type"] as? String == "user_message",
              payload["message"] as? String == text
        else { return false }
        return true
    }

    private static func visibleMessage(_ event: [String: Any], offset: UInt64) -> CodexVisibleMessage? {
        guard event["type"] as? String == "response_item", let item = event["payload"] as? [String: Any],
              item["type"] as? String == "message", item["channel"] as? String != "analysis",
              let role = item["role"] as? String, ["user", "assistant"].contains(role) else { return nil }
        let text = (item["content"] as? [[String: Any]])?.compactMap { part -> String? in
            guard let type = part["type"] as? String, ["input_text", "output_text", "text"].contains(type)
            else { return nil }
            return part["text"] as? String
        }.joined(separator: "\n") ?? ""
        guard !text.isEmpty else { return nil }
        let id = (item["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "rollout-position:\(offset)"
        return .init(
            role: role == "user" ? .user : .assistant,
            text: text,
            id: id,
        )
    }
}

extension NativeChatRolloutHistory {
    /// The login home and the Cockpit's other account homes (`Accounts/<id>/CodexHome`) next to the
    /// history home. The thread's own metadata names the file and its header must name the thread.
    static func accountHomes(history: URL, login: URL) -> [URL] {
        var homes = [login]
        guard history.lastPathComponent == "CodexHome" else { return homes }
        let accounts = history.deletingLastPathComponent().deletingLastPathComponent()
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: accounts, includingPropertiesForKeys: nil, options: .skipsHiddenFiles,
        )) ?? []
        homes += entries.map { $0.appending(path: "CodexHome", directoryHint: .isDirectory) }
        return homes
    }
}
