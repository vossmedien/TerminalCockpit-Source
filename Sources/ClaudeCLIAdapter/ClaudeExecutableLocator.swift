import Foundation

/// Finds the native `claude` executable on the login shell PATH or in its usual install places.
public enum ClaudeExecutableLocator {
    public static func locate(environment: [String: String]) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/claude" }
            + ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map(URL.init(fileURLWithPath:))
    }
}
