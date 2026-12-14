import Foundation

public struct SensitiveValueRedactor: Sendable {
    public init() {}

    public func redact(_ value: String) -> String {
        Self.apply(Self.rules, to: value.replacingOccurrences(of: NSHomeDirectory(), with: "$HOME"))
    }

    /// Keys, tokens and passwords only, for text the user wrote and reads again: their e-mail
    /// addresses, paths and words like "Mail-Konto" (which reads as a device code) stay.
    public func redactSecrets(_ value: String) -> String {
        Self.apply(Self.rules.filter { !Self.personalReplacements.contains($0.replacement) }, to: value)
    }

    private static let personalReplacements: Set = ["<redacted-device-code>", "<redacted-email>"]

    private static func apply(_ rules: [(pattern: String, replacement: String)], to value: String) -> String {
        rules.reduce(value) { result, rule in
            result.replacingOccurrences(
                of: rule.pattern, with: rule.replacement, options: [.regularExpression, .caseInsensitive],
            )
        }
    }

    public func redact(_ metadata: [String: String]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: metadata.map { key, value in
            let safeValue = Self.sensitiveKeys.contains(key.lowercased()) ? "<redacted>" : redact(value)
            return (redact(key), safeValue)
        })
    }

    private static let sensitiveKeys: Set<String> = [
        "access_token", "api_key", "authorization", "client_secret", "credential", "device_code",
        "id_token", "password", "refresh_token", "token",
    ]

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
        (#"\b[A-Z0-9]{4}-[A-Z0-9]{4,8}\b"#, "<redacted-device-code>"),
        (#"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#, "<redacted-email>"),
        (
            #"\"(?:access_token|refresh_token|id_token|device_code|client_secret|password|api_key)\"\s*:\s*\"[^\"]+\""#,
            "\"secret\":\"<redacted>\"",
        ),
    ]
}
