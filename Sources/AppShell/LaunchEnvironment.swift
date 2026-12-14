import CodexRuntime
import Darwin
import Foundation
import OSLog

/// A tile may start the Cockpit again from a session that lives in a home of its own (an OpenCode
/// account's `OpenCodeHome`), directly or through a script that hands its `HOME` on. Every child
/// would inherit that home: the login shell finds no profile there, so new tiles lose Homebrew, the
/// user's SSH keys and Git configuration, and Claude's status line writes where the Cockpit never
/// looks, so a tile out of view never takes its brief (TC#67). Before anything starts, `HOME` is the
/// home of the user's account record again, `PATH` is the one an app gets from the Dock (the login
/// shell adds the user's own) and the isolation that came with the foreign home is dropped.
/// A launcher that moves the whole app on purpose says so with `CFFIXED_USER_HOME`, which Foundation
/// follows too (isolated candidates, the performance lab); that home stays. OpenCode tiles set their
/// own home in their launch environment and are not touched.
public enum LaunchEnvironment {
    struct Correction: Equatable {
        var set: [String: String] = [:]
        var unset: [String] = []
    }

    private static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "environment")

    /// What launchd gives an app started from the Dock or the Finder.
    static let dockPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    /// What an isolated session adds around its own home (`OpenCodeLaunchPlanner.environment`).
    static let isolationKeys: Set = [
        "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME", "GIT_CONFIG_GLOBAL", "ZDOTDIR",
    ]
    static let isolationPrefix = "OPENCODE_"

    /// nil while `HOME` already is the home this process belongs in.
    static func correction(for environment: [String: String], accountHome: String?) -> Correction? {
        let relocated = environment["CFFIXED_USER_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
        guard let home = relocated ?? accountHome, home.hasPrefix("/") else { return nil }
        if let current = environment["HOME"], isSameDirectory(current, home) {
            return nil
        }
        let dropped = environment.keys.filter { isolationKeys.contains($0) || $0.hasPrefix(isolationPrefix) }
        return Correction(set: ["HOME": home, "PATH": dockPath], unset: dropped.sorted())
    }

    static func isSameDirectory(_ first: String, _ second: String) -> Bool {
        func resolved(_ path: String) -> String {
            URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().path
        }
        return first.hasPrefix("/") && resolved(first) == resolved(second)
    }

    /// The environment children inherit once the correction is applied.
    static func corrected(_ environment: [String: String], accountHome: String?) -> [String: String] {
        guard let correction = correction(for: environment, accountHome: accountHome) else { return environment }
        return environment.filter { !correction.unset.contains($0.key) }
            .merging(correction.set) { _, new in new }
    }

    /// Applies it to this process; true when `HOME` was not the user's. Logs names, never values.
    @discardableResult
    public static func run() -> Bool {
        let accountHome = try? CodexProviderCredential.commandHomeDirectory()
        guard let correction = correction(for: ProcessInfo.processInfo.environment, accountHome: accountHome)
        else { return false }
        for key in correction.unset {
            unsetenv(key)
        }
        for (key, value) in correction.set {
            setenv(key, value, 1)
        }
        let names = correction.unset.joined(separator: ", ")
        logger.notice("HOME was not the user's home: set HOME and PATH anew, dropped [\(names, privacy: .public)]")
        return true
    }
}
