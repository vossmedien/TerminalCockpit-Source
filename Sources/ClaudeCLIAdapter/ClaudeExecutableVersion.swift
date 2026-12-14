import Darwin
import Foundation

/// Which Claude Code build a running session uses and which one a new start would use. Claude
/// installs updates itself into a folder of versions and moves its launcher link; a running
/// process keeps the build it started with.
public enum ClaudeExecutableVersion {
    /// The file the process executes, with links resolved.
    public static func executablePath(of processIdentifier: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(processIdentifier, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(bytes: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, encoding: .utf8)
    }

    /// The build the launcher points to now.
    public static func currentPath(environment: [String: String]) -> String? {
        ClaudeExecutableLocator.locate(environment: environment)?.resolvingSymlinksInPath().path
    }

    /// An older build of the same installation: another file in the same folder of versions.
    public static func isOutdated(running: String, current: String) -> Bool {
        running != current
            && (running as NSString).deletingLastPathComponent == (current as NSString).deletingLastPathComponent
    }

    /// "2.1.283" for ".../versions/2.1.283".
    public static func version(of path: String) -> String {
        (path as NSString).lastPathComponent
    }
}
