import CryptoKit
import Foundation

/// Claude Code's own receipt for a submitted prompt. The Cockpit hook runs on `UserPromptSubmit`, which
/// fires within a second of the Return, also for a prompt queued behind a running turn (PTY probe with
/// Claude Code 2.1.304, 20.10.2026), long before the transcript names it. It appends one line per prompt:
/// the time, a digest of the prompt and Claude's `prompt_id`; never the text.
///
/// The digest ignores ASCII whitespace and the `<pasted_content id="…">` frame Claude puts around a long
/// paste, so the Cockpit can recompute it from the text it sent. A receipt proves that the prompt arrived,
/// not which turn took it in: Claude gives a prompt queued behind a running turn that turn's `prompt_id`,
/// and results are read by transcript record, so only the transcript binds a turn.
public struct ClaudePromptAcknowledgement: Equatable, Sendable {
    public let date: Date
    public let digest: String
    public let promptID: String?

    public init(date: Date, digest: String, promptID: String?) {
        self.date = date
        self.digest = digest
        self.promptID = promptID
    }

    static let filePrefix = "prompt-acks-"
    /// The hook trims a file past this size to its last `keptLines` lines.
    static let maximumBytes = 65536
    static let keptLines = 200
    /// The hook's clock has whole seconds; a receipt may name the second before `since`.
    static let clockSlack: TimeInterval = 2

    public static func fileURL(forTile tile: UUID, directory: URL = ClaudeUsageBridge.directory) -> URL {
        directory.appending(path: "\(filePrefix)\(tile.uuidString).log")
    }

    /// The same normalisation as the hook: frame tags out, ASCII whitespace out, SHA-256 in hex.
    public static func digest(of text: String) -> String {
        let unframed = text.replacingOccurrences(
            of: #"</?pasted_content id="[^"\n]*">"#, with: "", options: .regularExpression,
        )
        let bytes = unframed.utf8.filter { ![0x20, 0x09, 0x0A, 0x0D, 0x0B, 0x0C].contains($0) }
        return SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
    }

    /// The receipt of `text` submitted to the tile's Claude at or after `since`, if the hook wrote one.
    public static func find(
        _ text: String, tile: UUID, since: Date, directory: URL = ClaudeUsageBridge.directory,
    ) -> Self? {
        let digest = digest(of: text)
        return read(tile: tile, directory: directory).last {
            $0.digest == digest && $0.date >= since.addingTimeInterval(-clockSlack)
        }
    }

    /// Whether the hook recorded any prompt for the tile at or after `since`, whatever its text.
    public static func any(tile: UUID, since: Date, directory: URL = ClaudeUsageBridge.directory) -> Bool {
        read(tile: tile, directory: directory).contains { $0.date >= since.addingTimeInterval(-clockSlack) }
    }

    static func read(tile: UUID, directory: URL) -> [Self] {
        guard let data = try? Data(contentsOf: fileURL(forTile: tile, directory: directory)),
              let text = String(bytes: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 2, let seconds = TimeInterval(fields[0]), fields[1].count == 64 else { return nil }
            return Self(
                date: Date(timeIntervalSince1970: seconds), digest: String(fields[1]),
                promptID: fields.count > 2 ? String(fields[2]) : nil,
            )
        }
    }
}
