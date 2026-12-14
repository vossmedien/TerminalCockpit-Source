import Foundation

/// Filesystem checks that must not run on the AppShell view path. Callers use this from a
/// detached task so a slow or unavailable volume cannot stall the main actor.
public enum LocalDirectoryProbe {
    public static func exists(at path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }
}
