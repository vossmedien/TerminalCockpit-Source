import Foundation

/// Codex's own update path: `codex update` installs a new release into its folder of releases
/// and moves the launcher link; a running process keeps the release it started with.
public enum CodexSelfUpdate {
    /// The build a new start would use, with links resolved.
    public static func currentExecutablePath(environment: [String: String]) -> String? {
        (try? CodexExecutableLocator().locate(environment: environment))?.url.resolvingSymlinksInPath().path
    }

    /// "0.159.0" for ".../standalone/releases/0.159.0-aarch64-apple-darwin/bin/codex"; `nil` for a
    /// Codex installed elsewhere (Homebrew, npm), whose release the Cockpit cannot tell.
    public static func release(of path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard let index = parts.lastIndex(of: "releases"), index + 1 < parts.count else { return nil }
        return parts[index + 1].split(separator: "-").first.map(String.init)
    }

    /// Another release in Codex's own folder of releases than the one a new start would use.
    public static func isOutdated(running: String, current: String) -> Bool {
        guard let running = release(of: running), let current = release(of: current) else { return false }
        return running != current
    }

    /// Runs `codex update` the way a user would, without a terminal and with a bounded wait.
    public static func run(executable: String, timeout: TimeInterval = 180) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["update"]
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        process.environment = [
            "HOME": home, "USER": NSUserName(), "LOGNAME": NSUserName(), "LANG": "de_DE.UTF-8",
            "TMPDIR": NSTemporaryDirectory(), "CODEX_NON_INTERACTIVE": "1",
            "PATH": "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.5)
        }
        guard !process.isRunning else {
            process.terminate()
            return false
        }
        return process.terminationStatus == 0
    }
}
