import CoreDomain
import Foundation

/// A Claude Code account: the local login (`~/.claude`) or an isolated configuration directory.
struct ClaudeAccount: Codable, Equatable, Identifiable {
    let id: AccountID
    var alias: String
    let isolated: Bool
    /// The share of the quota kept back: at or below it a switch group moves this account's work on.
    /// `nil` (or 0) means no reserve. Older stored accounts have no value.
    var workReservePercent: Int?
    /// Absent on existing subscription profiles; decoding never migrates their authentication.
    var apiKey: Bool?
    /// Optional routing metadata for API keys that can access multiple workspaces.
    var workspaceID: String?

    var isAPI: Bool {
        apiKey == true
    }

    static func isValidWorkspaceID(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return true }
        guard value.hasPrefix("wrkspc_"), value.count > 7 else { return false }
        return value.dropFirst(7).utf8.allSatisfy {
            (48 ... 57).contains($0) || (65 ... 90).contains($0) || (97 ... 122).contains($0)
        }
    }
}
