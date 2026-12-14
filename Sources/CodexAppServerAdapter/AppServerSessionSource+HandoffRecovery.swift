import CodexAppServerProtocol
import Foundation

public extension AppServerSessionSource {
    /// Reads the exact user instruction injected for this handoff from this account's rollout only.
    /// The app-server does not expose injected items through `thread/read` or `turn/list`.
    func readInjectedHandoffText(threadID: String) async throws -> String? {
        let thread = try await appServerConnection().readThread(id: threadID).thread
        guard let path = thread.path else { return nil }
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let sessions = profile.historyDirectory.appending(path: "sessions", directoryHint: .isDirectory)
            .resolvingSymlinksInPath()
        guard file.path.hasPrefix(sessions.path + "/"), FileManager.default.fileExists(atPath: file.path) else {
            return nil
        }
        return try Self.handoffText(in: file)
    }
}

private extension AppServerSessionSource {
    static let handoffRecoveryByteLimit = 8 * 1024 * 1024

    static func handoffText(in file: URL) throws -> String? {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let start = size > UInt64(handoffRecoveryByteLimit) ? size - UInt64(handoffRecoveryByteLimit) : 0
        try handle.seek(toOffset: start)
        let data = try handle.readToEnd() ?? Data()
        let text = String(bytes: data, encoding: .utf8) ?? ""
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        for line in lines.reversed() {
            guard let data = String(line).data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = handoffText(in: event)
            else { continue }
            return text
        }
        return nil
    }

    static func handoffText(in event: [String: Any]) -> String? {
        guard event["type"] as? String == "response_item" else { return nil }
        let payload = event["payload"] as? [String: Any]
        let item = (payload?["item"] as? [String: Any]) ?? payload ?? (event["item"] as? [String: Any])
        guard let item, item["role"] as? String == "user",
              let content = item["content"] as? [[String: Any]]
        else { return nil }
        let text = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
        return lastPlan(in: text)
    }
}

extension AppServerSessionSource {
    static func lastPlan(in handoff: String) -> String? {
        let headings = ["## Letzter Plan\n\n", "## Latest Plan\n\n"]
        let titles = ["# Session-Übergabe", "# Session handoff"]
        guard titles.contains(where: handoff.hasPrefix),
              let start = headings.compactMap({ handoff.range(of: $0)?.upperBound }).min() else {
            return nil
        }
        let remainder = handoff[start...]
        let endings = [
            "\n\n## Begrenzte sichtbare Historie",
            "\n\n## Limited Visible History",
            "\n\nPrüfe Projektzustand und Dateien, bevor du die Arbeit fortsetzt.",
            "\n\nCheck the project state and files before continuing.",
        ]
        let end = endings.compactMap { remainder.range(of: $0)?.lowerBound }.min() ?? remainder.endIndex
        let plan = String(remainder[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        return plan.isEmpty ? nil : plan
    }
}
