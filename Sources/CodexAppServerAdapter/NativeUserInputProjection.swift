import CodexAPI
import Foundation

/// Adds only bounded user-message evidence. Question/answer identity is projected separately.
struct NativeUserInputProjection {
    private(set) var inputs: [CodexNativeUserInput] = []
    private static let maximumTextBytes = 256 * 1024

    mutating func observe(_ event: [String: Any]) {
        guard event["type"] as? String == "response_item",
              let payload = event["payload"] as? [String: Any],
              payload["type"] as? String == "message", payload["role"] as? String == "user",
              let date = Self.date(event["timestamp"]),
              let content = payload["content"] as? [[String: Any]],
              let text = Self.text(content) else { return }
        inputs.append(.init(date: date, text: text))
        if inputs.count > CodexNativeWaitingSnapshot.maximumRecentUserInputs {
            inputs.removeFirst(inputs.count - CodexNativeWaitingSnapshot.maximumRecentUserInputs)
        }
    }

    private static func text(_ content: [[String: Any]]) -> String? {
        var parts: [String] = []
        var bytes = 0
        for part in content where part["type"] as? String == "input_text" {
            guard let text = part["text"] as? String else { return nil }
            bytes += text.utf8.count + (parts.isEmpty ? 0 : 1)
            guard bytes <= maximumTextBytes else { return nil }
            parts.append(text)
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String, text.utf8.count <= 64,
              text.range(
                  of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2})$"#,
                  options: .regularExpression,
              ) == text.startIndex ..< text.endIndex,
              let zone = timeZone(text) else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = text
            .contains(".") ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        guard let date = formatter.date(from: text), date.timeIntervalSince1970.isFinite,
              matchesComponents(date, text: text, zone: zone) else { return nil }
        return date
    }

    private static func timeZone(_ text: String) -> TimeZone? {
        if text.hasSuffix("Z") {
            return TimeZone(secondsFromGMT: 0)
        }
        let suffix = String(text.suffix(6))
        let pieces = suffix.dropFirst().split(separator: ":").compactMap { Int($0) }
        guard pieces.count == 2, pieces[0] < 24, pieces[1] < 60 else { return nil }
        let offset = (pieces[0] * 3600 + pieces[1] * 60) * (suffix.hasPrefix("-") ? -1 : 1)
        return TimeZone(secondsFromGMT: offset)
    }

    private static func matchesComponents(_ date: Date, text: String, zone: TimeZone) -> Bool {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = zone
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let expected = text.prefix(19).split(whereSeparator: { "-T:".contains($0) }).compactMap { Int($0) }
        return expected == [
            components.year,
            components.month,
            components.day,
            components.hour,
            components.minute,
            components.second,
        ]
        .compactMap(\.self)
    }
}
