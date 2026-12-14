import Foundation

/// Fast mode and Claude's ultracode, chosen per session in the Cockpit and kept for its next
/// start: keyed by the tile for Claude, by the thread for Codex. Neither CLI keeps them itself for
/// a resumed session, and typing their commands could save them as the account's default.
public enum SessionSpeedStore {
    public enum Option: String, Sendable {
        case fast
        case ultracode
    }

    private static let key = "cockpit.sessions.speed-options"
    private static let fastResetKey = "cockpit.sessions.fast-off-20261008"

    /// Apply the user's one-time Fast-off choice to saved launch settings. A later explicit
    /// per-session switch remains possible and is not undone at the next app start.
    public static func clearSavedFastOnce(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: fastResetKey) else { return }
        var all = stored(defaults)
        for id in all.keys {
            all[id] = all[id]?.filter { $0 != Option.fast.rawValue }
            if all[id]?.isEmpty == true {
                all[id] = nil
            }
        }
        defaults.set(all, forKey: key)
        defaults.set(true, forKey: fastResetKey)
    }

    public static func isOn(_ option: Option, for id: String, defaults: UserDefaults = .standard) -> Bool {
        stored(defaults)[id]?.contains(option.rawValue) == true
    }

    public static func set(_ option: Option, _ on: Bool, for id: String, defaults: UserDefaults = .standard) {
        var all = stored(defaults)
        var options = Set(all[id] ?? [])
        if on {
            options.insert(option.rawValue)
        } else {
            options.remove(option.rawValue)
        }
        all[id] = options.isEmpty ? nil : options.sorted()
        defaults.set(all, forKey: key)
    }

    private static func stored(_ defaults: UserDefaults) -> [String: [String]] {
        defaults.dictionary(forKey: key) as? [String: [String]] ?? [:]
    }
}
