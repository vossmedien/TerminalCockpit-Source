import Foundation

/// Locates the installed Antigravity CLI (`agy`) without relying on a shell login profile.
public enum AntigravityExecutableLocator {
    public static func locate(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default,
    ) -> URL? {
        for path in candidatePaths(environment: environment, fileManager: fileManager)
            where fileManager.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    public static func candidatePaths(
        environment: [String: String],
        fileManager: FileManager = .default,
    ) -> [String] {
        var candidates: [String] = []
        if let rawPath = environment["PATH"] {
            for entry in rawPath.split(separator: ":") where !entry.isEmpty {
                candidates.append(URL(fileURLWithPath: String(entry)).appending(path: "agy").path)
            }
        }
        let home = realHomePath(environment: environment, fileManager: fileManager)
        candidates.append("\(home)/.local/bin/agy")
        candidates.append("/opt/homebrew/bin/agy")
        candidates.append("/usr/local/bin/agy")
        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted }
    }

    static func realHomePath(
        environment: [String: String],
        fileManager: FileManager = .default,
    ) -> String {
        if let home = environment["HOME"], !home.isEmpty {
            return home
        }
        return fileManager.homeDirectoryForCurrentUser.path
    }
}
