import Foundation

/// A session ID in OpenCode's own descending form, so the Cockpit can name a new conversation before it
/// starts. `opencode --session <id>` continues that session or creates it with exactly this ID
/// (`--help` of 2.2.5). Probed 9.11.2026: `run --session ses_e3e582283ffe…` created the session under
/// that ID; an ascending ID (`ses_01a1…`) never started. A runtime switch checkpoints its target's thread
/// before the target process runs, so a new OpenCode conversation needs its identity up front (TC#35).
public enum OpenCodeSessionIdentifier {
    private static let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")

    /// `ses_` + 12 hex digits of the inverted `milliseconds * 0x1000` (newest sorts first) + 14 base62.
    public static func make(now: Date = Date()) -> String {
        var generator = SystemRandomNumberGenerator()
        return make(now: now, using: &generator)
    }

    public static func make(now: Date, using generator: inout some RandomNumberGenerator) -> String {
        let milliseconds = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        let descending = ~(milliseconds &* 0x1000) & 0xFFFF_FFFF_FFFF
        let hex = String(descending, radix: 16)
        let random = (0 ..< 14).map { _ in alphabet[Int.random(in: 0 ..< alphabet.count, using: &generator)] }
        return "ses_" + String(repeating: "0", count: 12 - hex.count) + hex + String(random)
    }

    /// `ses_` plus 26 base62 characters: the native identifier contract.
    public static func isNative(_ value: String) -> Bool {
        value.hasPrefix("ses_") && value.utf8.count == 30
            && value.dropFirst(4).allSatisfy { alphabet.contains($0) }
    }
}
