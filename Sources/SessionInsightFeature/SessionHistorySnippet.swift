import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// At most 240 characters of a message around its first match, whitespace collapsed and secrets
/// redacted. Redaction sees more than the snippet (a short message whole, else the match ±600
/// characters widened to whitespace), so a token cut at the snippet's edge is still recognised.
struct SessionHistorySnippet {
    static let maximumLength = 240
    static let margin = 600

    let text: String
    /// Character offset of the match in `text`; nil when the match itself was redacted.
    let matchOffset: Int?

    init(text message: String, match: Range<String.Index>, query: String) {
        let redacted = Self.collapsed(SessionHistoryRedaction.secrets(String(Self.window(message, around: match))))
        let needle = Self.collapsed(query)
        guard let found = redacted.range(of: needle, options: .caseInsensitive) else {
            text = Self.cut(redacted, around: redacted.startIndex ..< redacted.startIndex).text
            matchOffset = nil
            return
        }
        (text, matchOffset) = Self.cut(redacted, around: found)
    }

    /// The whole message when it is short or holds a private key (whose block may outrun any window).
    static func window(_ text: String, around match: Range<String.Index>) -> Substring {
        guard text.utf8.count > 16384, !text.contains("PRIVATE KEY-----") else { return text[...] }
        let lower = text.index(match.lowerBound, offsetBy: -margin, limitedBy: text.startIndex) ?? text.startIndex
        let upper = text.index(match.upperBound, offsetBy: margin, limitedBy: text.endIndex) ?? text.endIndex
        let start = text[..<lower].lastIndex(where: \.isWhitespace) ?? text.startIndex
        let end = text[upper...].firstIndex(where: \.isWhitespace) ?? text.endIndex
        return text[start ..< end]
    }

    static func collapsed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The characters around `range`; "…" marks each cut side and counts toward the 240.
    static func cut(_ text: String, around range: Range<String.Index>) -> (text: String, matchOffset: Int) {
        let matchStart = text.distance(from: text.startIndex, to: range.lowerBound)
        let count = text.count
        guard count > maximumLength else { return (text, matchStart) }
        let room = maximumLength - 2
        let matchLength = min(text.distance(from: range.lowerBound, to: range.upperBound), room)
        let upper = min(count, max(0, matchStart - (room - matchLength) / 2) + room)
        let lower = max(0, upper - room)
        let prefix = lower > 0 ? "…" : "", suffix = upper < count ? "…" : ""
        let slice = text[text.index(text.startIndex, offsetBy: lower) ..< text.index(text.startIndex, offsetBy: upper)]
        return (prefix + slice + suffix, matchStart - lower + prefix.count)
    }
}

/// The rules of `SensitiveValueRedactor.redactSecrets` (Diagnostics): keys, tokens and passwords,
/// while paths and e-mail addresses stay. Mirrored because neither this feature nor the helper
/// may link Diagnostics; `CommandPaletteHistoryTests` keeps both equal.
enum SessionHistoryRedaction {
    static func secrets(_ value: String) -> String {
        rules.reduce(value) { result, rule in
            result.replacingOccurrences(
                of: rule.pattern, with: rule.replacement, options: [.regularExpression, .caseInsensitive],
            )
        }
    }

    private static let rules: [(pattern: String, replacement: String)] = [
        (
            #"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#,
            "<redacted-private-key>",
        ),
        (#"\bsk-[A-Za-z0-9_-]{12,}\b"#, "<redacted-api-key>"),
        (#"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\b"#, "<redacted-token>"),
        (#"\b(?:AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{30,}|xox[abprs]-[A-Za-z0-9-]{10,})\b"#, "<redacted-api-key>"),
        (#"\b(password|passwort|api[_-]?key|secret|token)(\s*[:=]\s*)\S{6,}"#, "$1$2<redacted>"),
        (#"\bBearer\s+[A-Za-z0-9._~+/=-]+"#, "Bearer <redacted>"),
        (#"\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b"#, "<redacted-jwt>"),
        (
            #"\"(?:access_token|refresh_token|id_token|device_code|client_secret|password|api_key)\"\s*:\s*\"[^\"]+\""#,
            "\"secret\":\"<redacted>\"",
        ),
    ]
}
