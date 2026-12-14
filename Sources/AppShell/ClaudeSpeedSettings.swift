import Foundation
import SessionFeature

/// Claude's ultracode and Fast mode for a tile's next start, as launch settings: `--settings`
/// takes both for this session only (Claude Code 2.1.285), while `/fast` and `/effort` typed into
/// the CLI may save themselves as the account's default for every new session.
enum ClaudeSpeedSettings {
    static func merged(_ settings: String?, tileID: String?) -> String? {
        guard let tileID else { return settings }
        return merged(
            settings,
            ultracode: SessionSpeedStore.isOn(.ultracode, for: tileID),
            fast: SessionSpeedStore.isOn(.fast, for: tileID),
        )
    }

    static func merged(_ settings: String?, ultracode: Bool, fast: Bool) -> String? {
        guard ultracode || fast else { return settings }
        let parsed = settings.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
        var object = parsed as? [String: Any] ?? [:]
        if ultracode {
            object["ultracode"] = true
        }
        if fast {
            object["fastMode"] = true
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return settings
        }
        return String(bytes: data, encoding: .utf8) ?? settings
    }
}
