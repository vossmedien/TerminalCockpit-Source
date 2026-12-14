import Foundation
import Synchronization

/// Whether the Cockpit's own MCP server (`terminal_cockpit`) is still connected in a Claude session, as
/// its transcript tells it. Claude Code serves a stdio server only while the server's process lives and
/// never starts a lost one again by itself: after the Cockpit restarted on 18.11.2026 worker bb0f14be
/// lost it at 08:43:35 and spent 307 goal rounds saying it could not report. Claude names the loss in
/// its next turn (`mcp_instructions_delta` removing the server) and a new connection the same way, or
/// in the reply to `/mcp reconnect terminal_cockpit` ("Reconnected to terminal_cockpit.").
struct CockpitToolsConnectionTracker: Sendable {
    /// When Claude last named the server lost; nil while it is connected or the tail says nothing.
    private(set) var disconnectedAt: Date?

    mutating func observe(_ record: [String: Any], date: Date?) {
        let server = ClaudeCockpitTools.serverName
        switch record["type"] as? String {
        case "attachment":
            guard let attachment = record["attachment"] as? [String: Any],
                  attachment["type"] as? String == "mcp_instructions_delta" else { return }
            if (attachment["addedNames"] as? [String])?.contains(server) == true {
                disconnectedAt = nil
            } else if (attachment["removedNames"] as? [String])?.contains(server) == true {
                disconnectedAt = date ?? disconnectedAt ?? .distantPast
            }
        case "user", "system":
            if disconnectedAt != nil, Self.confirmsReconnect(Self.text(of: record), server: server) {
                disconnectedAt = nil
            }
        default: break
        }
    }

    /// Only the plain success line: "Reconnected to terminal_cockpit, but couldn't load its tools" is none.
    /// The name may come quoted or in its display form ("terminal-cockpit").
    static func confirmsReconnect(_ text: String, server: String) -> Bool {
        guard let range = text.range(of: "Reconnected to ") else { return false }
        let rest = String(text[range.upperBound...].prefix(server.count + 3))
            .replacingOccurrences(of: "-", with: "_")
        return rest.contains(server) && !text[range.upperBound...].contains(", but ")
    }

    private static func text(of record: [String: Any]) -> String {
        if let content = record["content"] as? String {
            return content
        }
        let content = (record["message"] as? [String: Any])?["content"]
        if let text = content as? String {
            return text
        }
        return (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
}

/// An index of the durable connection events in each transcript. The first check (including after
/// app restart) reads the history; subsequent checks inspect only bytes appended to that file.
final class CockpitToolsConnectionHistory: Sendable {
    static let shared = CockpitToolsConnectionHistory()

    private struct Checkpoint: Sendable {
        let file: ClaudeFileStatus
        var offset: UInt64 = 0
        var tracker = CockpitToolsConnectionTracker()
    }

    private let checkpoints = Mutex(NSCache<NSURL, Box>())
    private final class Box {
        let value: Checkpoint
        init(_ value: Checkpoint) {
            self.value = value
        }
    }

    init() {
        checkpoints.withLock { $0.countLimit = 512 }
    }

    func disconnectedAt(in url: URL) -> Date? {
        // The transcript reader's per-path flight ensures concurrent checks advance a checkpoint in order.
        ClaudeTranscript.ReadCache.flight(for: url.path).withLock {
            let previous = checkpoints.withLock { $0.object(forKey: url as NSURL)?.value }
            guard let file = ClaudeFileStatus(url) else { return previous?.tracker.disconnectedAt }
            if let previous, previous.file == file {
                return previous.tracker.disconnectedAt
            }
            var current = Checkpoint(file: file)
            if let previous, previous.file.isSameFile(as: file), previous.file.size < file.size {
                current.offset = previous.offset
                current.tracker = previous.tracker
            }
            do {
                try scan(url, into: &current)
            } catch {
                return previous?.tracker.disconnectedAt
            }
            checkpoints.withLock { $0.setObject(Box(current), forKey: url as NSURL) }
            return current.tracker.disconnectedAt
        }
    }

    private func scan(_ url: URL, into checkpoint: inout Checkpoint) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: checkpoint.offset)
        var pending = Data()
        var remaining = checkpoint.file.size - checkpoint.offset
        while remaining > 0 {
            guard let chunk = try handle.read(upToCount: Int(min(remaining, 256 << 10))), !chunk.isEmpty else {
                throw CocoaError(.fileReadUnknown)
            }
            remaining -= UInt64(chunk.count)
            pending.append(chunk)
            guard let end = pending.lastIndex(of: 0x0A) else { continue }
            let count = pending.distance(from: pending.startIndex, to: end) + 1
            // Screenshots and tool results need no JSON decoding.
            let complete = pending.prefix(count)
            if Self.markers.contains(where: { complete.range(of: $0) != nil }) {
                ClaudeTranscript.ReadCache.visitRecords(in: complete, path: nil, start: 0) {
                    guard $0["isSidechain"] as? Bool != true else { return }
                    let date = ($0["timestamp"] as? String).flatMap { ClaudeTranscriptDate.parse($0) }
                    checkpoint.tracker.observe($0, date: date)
                }
            }
            checkpoint.offset += UInt64(count)
            pending.removeFirst(count)
        }
    }

    private static let markers = ["mcp_instructions_delta", "Reconnected to "].map { Data($0.utf8) }
}

public extension ClaudeTranscript {
    static func readCheckingCockpitTools(
        sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?, tailBytes: Int,
    ) -> Self? {
        guard var transcript = read(
            sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: configurationDirectory,
            tailBytes: tailBytes,
        ) else { return nil }
        transcript.updateCockpitToolsConnection(
            sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: configurationDirectory,
        )
        return transcript
    }

    mutating func updateCockpitToolsConnection(
        sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?,
    ) {
        let url = ClaudeTranscriptStore.transcriptURL(
            sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: configurationDirectory,
        )
        cockpitToolsDisconnectedAt = CockpitToolsConnectionHistory.shared.disconnectedAt(in: url)
    }
}
