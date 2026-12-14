import Foundation

extension NativeQuestionRollout {
    private static let maximumInputProofBytes = 32 * 1024 * 1024

    /// Only the native writer's complete, dated record can prove input in a pre-existing turn.
    static func proveUserInput(
        file: URL, sessions: URL, threadID: String, turnIDs: Set<String>, text: String, since: Date,
    ) async throws -> String? {
        try await Task.detached(priority: .utility) {
            let source = file.standardizedFileURL.resolvingSymlinksInPath()
            let root = sessions.standardizedFileURL.resolvingSymlinksInPath()
            guard source.path.hasPrefix(root.path + "/"), source.pathExtension == "jsonl",
                  let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= Self.maximumInputProofBytes else { return nil }
            let data = try Data(contentsOf: source, options: .mappedIfSafe)
            guard data.last == 0x0A else { return nil }
            let lines = data.split(separator: 0x0A)
            guard let header = lines.first.flatMap({ Self.object(Data($0)) }),
                  header["type"] as? String == "session_meta",
                  let identity = header["payload"] as? [String: Any],
                  identity["id"] as? String == threadID else { return nil }
            let dates = ISO8601DateFormatter()
            dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var awaitingConfirmation: String?
            for line in lines.dropFirst() {
                try Task.checkCancellation()
                guard let event = Self.object(Data(line)) else { return nil }
                if let turnID = awaitingConfirmation {
                    awaitingConfirmation = nil
                    if let payload = event["payload"] as? [String: Any],
                       event["type"] as? String == "event_msg",
                       payload["type"] as? String == "user_message",
                       payload["message"] as? String == text {
                        return turnID
                    }
                }
                awaitingConfirmation = Self.candidateTurn(
                    event, text: text, turnIDs: turnIDs, since: since, dates: dates,
                )
            }
            return nil
        }.value
    }

    private static func candidateTurn(
        _ event: [String: Any], text: String, turnIDs: Set<String>, since: Date,
        dates: ISO8601DateFormatter,
    ) -> String? {
        guard event["type"] as? String == "response_item",
              let payload = event["payload"] as? [String: Any],
              payload["type"] as? String == "message", payload["role"] as? String == "user",
              let content = payload["content"] as? [[String: Any]],
              content.compactMap({ $0["type"] as? String == "input_text" ? $0["text"] as? String : nil })
              .joined(separator: "\n") == text,
              let metadata = event["metadata"] as? [String: Any],
              let retained = metadata["retained_source"] as? [String: Any],
              retained["complete"] as? Bool == true,
              let id = retained["id"] as? [String: Any],
              let turnID = id["turn_id"] as? String, turnIDs.contains(turnID),
              let stamp = event["timestamp"] as? String,
              let date = dates.date(from: stamp), date >= since else { return nil }
        return turnID
    }
}
