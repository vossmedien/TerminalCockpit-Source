import Foundation

/// One user or assistant message extracted from an Antigravity CLI (`agy`) transcript log.
public struct AntigravityTranscriptMessage: Equatable, Sendable {
    public enum Role: String, Equatable, Sendable {
        case user
        case assistant
    }

    public let stepIndex: Int
    public let role: Role
    public let text: String
    public let date: Date?
    public let endsTurn: Bool

    public init(stepIndex: Int, role: Role, text: String, date: Date? = nil, endsTurn: Bool = false) {
        self.stepIndex = stepIndex
        self.role = role
        self.text = text
        self.date = date
        self.endsTurn = endsTurn
    }
}

/// Reads user/assistant turns from Antigravity's `transcript.jsonl` without touching `agy` processes.
public enum AntigravityTranscriptReader {
    private struct RawLine: Decodable {
        enum CodingKeys: String, CodingKey {
            case stepIndex = "step_index"
            case source
            case type
            case createdAt = "created_at"
            case content
        }

        let stepIndex: Int?
        let source: String?
        let type: String?
        let createdAt: String?
        let content: String?
    }

    public static func transcriptURL(conversationID: String, home: URL) -> URL? {
        let trimmed = conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("..") else { return nil }
        return home
            .appending(path: ".gemini/antigravity-cli/brain", directoryHint: .isDirectory)
            .appending(path: trimmed, directoryHint: .isDirectory)
            .appending(path: ".system_generated/logs/transcript.jsonl", directoryHint: .notDirectory)
    }

    /// Returns `nil` when no transcript file exists yet for `conversationID`.
    public static func read(
        conversationID: String,
        home: URL? = nil,
        fileManager: FileManager = .default,
    ) throws -> [AntigravityTranscriptMessage]? {
        let resolvedHome = home ?? fileManager.homeDirectoryForCurrentUser
        guard let url = transcriptURL(conversationID: conversationID, home: resolvedHome),
              fileManager.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return parse(data)
    }

    public static func parse(_ data: Data) -> [AntigravityTranscriptMessage] {
        guard let content = String(data: data, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        let isoFractional = ISO8601DateFormatter()
        isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]

        var messages: [AntigravityTranscriptMessage] = []
        for (lineIndex, rawLine) in content.split(whereSeparator: \.isNewline).enumerated() {
            let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLine.isEmpty,
                  let lineData = trimmedLine.data(using: .utf8),
                  let entry = try? decoder.decode(RawLine.self, from: lineData),
                  let rawText = entry.content else { continue }
            let role: AntigravityTranscriptMessage.Role
            let text: String
            let endsTurn: Bool
            if entry.source == "USER_EXPLICIT", entry.type == "USER_INPUT" {
                role = .user
                text = unwrapUserRequest(rawText)
                endsTurn = false
            } else if entry.source == "MODEL", entry.type == "PLANNER_RESPONSE" {
                role = .assistant
                text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                endsTurn = true
            } else {
                continue
            }
            guard !text.isEmpty else { continue }
            let date = entry.createdAt.flatMap { isoFractional.date(from: $0) ?? isoPlain.date(from: $0) }
            messages.append(.init(
                stepIndex: entry.stepIndex ?? lineIndex,
                role: role,
                text: text,
                date: date,
                endsTurn: endsTurn,
            ))
        }
        return messages
    }

    private static func unwrapUserRequest(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let openTag = "<USER_REQUEST>"
        let closeTag = "</USER_REQUEST>"
        guard let start = trimmed.range(of: openTag)?.upperBound,
              let end = trimmed.range(of: closeTag, range: start ..< trimmed.endIndex)?.lowerBound
        else { return trimmed }
        return String(trimmed[start ..< end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
