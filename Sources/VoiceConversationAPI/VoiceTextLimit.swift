import Foundation

/// Provider and cloud limits are byte budgets. Keep complete UTF-8 scalars at the boundary.
public enum VoiceTextLimit {
    public static func prefix(_ text: String, utf8Bytes limit: Int) -> String {
        var bytes = Array(text.utf8.prefix(max(0, limit)))
        while !bytes.isEmpty {
            if let result = String(bytes: bytes, encoding: .utf8) {
                return result
            }
            bytes.removeLast()
        }
        return ""
    }
}
