import Foundation

public extension ClaudeTranscript {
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
