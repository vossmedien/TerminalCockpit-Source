import Foundation

public extension ClaudeTranscript {
    /// Reads past the initial 64 KB window up to 1.5 MB when early `api-request-shape` records
    /// pushed the start goal out of `ClaudeTranscriptHead.headBytes` (TC#317).
    static func startGoalConditionExtended(
        sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?,
    ) -> String? {
        if let short = startGoalCondition(
            sessionID: sessionID, workingDirectory: workingDirectory,
            configurationDirectory: configurationDirectory,
        ) {
            return short
        }
        return startGoalCondition(
            sessionID: sessionID, workingDirectory: workingDirectory,
            configurationDirectory: configurationDirectory, headBytes: 1_500_000,
        )
    }

    internal static func observeFallbackGoalCondition(_ record: [String: Any], condition: inout String?) {
        let type = record["type"] as? String
        guard type == "user" || type == "system" else { return }
        let raw: String
        if let content = record["content"] as? String {
            raw = content
        } else if let content = (record["message"] as? [String: Any])?["content"] as? String {
            raw = content
        } else {
            let blocks = (record["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            raw = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
        if raw.contains("Goal cleared") || raw.contains(GoalMarkers.noGoal) {
            condition = nil
            return
        }
        guard let range = raw.range(of: "Goal set:") else { return }
        let tail = String(raw[range.upperBound...])
            .replacingOccurrences(of: "</local-command-stdout>", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = tail.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        if !firstLine.isEmpty {
            condition = firstLine
        }
    }
}
