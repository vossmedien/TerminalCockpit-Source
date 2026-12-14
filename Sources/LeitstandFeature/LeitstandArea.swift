import Foundation

/// Protocol v1 version announced in `hello` (CockpitWeb `protocol/src/index.ts`).
public let leitstandProtocolVersion = 1

public enum LeitstandArea: String, CaseIterable, Codable, Sendable {
    case status, sessions, graph, events, questions, board, tasks, completions, activity, usage
    /// VPS rollouts for the hourly report only (TC#420); no browser watches it.
    case deploys
}

/// A row of an area. `id` is unique within the area and stable across publishes.
public protocol LeitstandRow: Encodable, Sendable {
    var id: String { get }
}

/// One encoder for every wire value: sorted keys make row comparison and golden tests deterministic,
/// and times are ISO 8601 in UTC as the protocol requires.
public enum LeitstandWire {
    public static func encode(_ value: some Encodable) -> Data? {
        try? makeEncoder().encode(value)
    }

    public static func text(_ value: some Encodable) -> String? {
        encode(value).flatMap { String(bytes: $0, encoding: .utf8) }
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func parseDate(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: text) {
            return date
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }
}
