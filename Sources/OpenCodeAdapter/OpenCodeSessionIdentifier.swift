import Foundation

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
