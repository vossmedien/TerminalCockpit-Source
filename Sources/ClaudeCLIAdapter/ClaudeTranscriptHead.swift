import Foundation

/// TC#294: a new worker's start argument `/goal …` is its first prompt, so its setup record and
/// "Goal set" stand at the very head of the transcript. Claude Code 2.1.337 writes 0.7–1.4 MB in a
/// worker's first minute (`api-request-shape`/`-blob` records), and the pollers' tail never reaches
/// back there; the next goal notice follows only the check at the first turn's end.
public extension ClaudeTranscript {
    /// The first records of a transcript; the start goal's records ended within 8 KB (06.12.2026).
    static let headBytes = 64000

    /// The goal the transcript's first records show set and not yet ended, as Claude quoted it.
    static func startGoalCondition(
        sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?, headBytes: Int = headBytes,
    ) -> String? {
        let url = ClaudeTranscriptStore.transcriptURL(
            sessionID: sessionID, workingDirectory: workingDirectory, configurationDirectory: configurationDirectory,
        )
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        // Only complete lines: the last one read may be cut at the window's end.
        guard let data = try? handle.read(upToCount: headBytes), let end = data.lastIndex(of: 0x0A) else {
            return nil
        }
        let head = parse(data.prefix(through: end), revision: "head")
        return head.hasActiveGoal ? head.goalCondition : nil
    }
}
