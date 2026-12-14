import Foundation

struct ProjectSessionScope: Sendable {
    private let project: URL
    private let commonDirectory: URL?

    init(projectURL: URL, fileManager: FileManager = .default) {
        project = Self.canonical(projectURL)
        commonDirectory = Self.commonDirectory(containing: project, fileManager: fileManager)
    }

    func contains(_ rawPath: String, fileManager: FileManager = .default) -> Bool {
        let candidate = Self.canonical(Self.url(for: rawPath, fileManager: fileManager))
        if candidate == project {
            return true
        }
        guard let commonDirectory else { return false }
        return Self.commonDirectory(containing: candidate, fileManager: fileManager) == commonDirectory
    }
}

private extension ProjectSessionScope {
    static func url(for path: String, fileManager: FileManager) -> URL {
        guard path == "~" || path.hasPrefix("~/") else {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let suffix = path.dropFirst(path == "~" ? 1 : 2)
        return fileManager.homeDirectoryForCurrentUser.appending(path: String(suffix), directoryHint: .isDirectory)
    }

    static func canonical(_ url: URL) -> URL {
        URL(fileURLWithPath: url.standardizedFileURL.resolvingSymlinksInPath().path, isDirectory: true)
    }

    static func commonDirectory(containing url: URL, fileManager: FileManager) -> URL? {
        var current = url
        while true {
            let marker = current.appending(path: ".git")
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: marker.path, isDirectory: &isDirectory) {
                // Stop at the nearest marker, including broken nested repositories.
                return commonDirectory(marker: marker, isDirectory: isDirectory.boolValue, fileManager: fileManager)
            }
            let parent = current.deletingLastPathComponent()
            guard parent.path != current.path else { return nil }
            current = parent
        }
    }

    static func commonDirectory(marker: URL, isDirectory: Bool, fileManager: FileManager) -> URL? {
        let gitDirectory: URL
        if isDirectory {
            gitDirectory = canonical(marker)
        } else {
            let checkout = marker.deletingLastPathComponent()
            guard let text = try? String(contentsOf: marker, encoding: .utf8),
                  text.hasPrefix("gitdir: "),
                  let directory = resolvedPath(String(text.dropFirst(8)), relativeTo: checkout)
            else { return nil }
            gitDirectory = directory
        }
        let common = gitDirectory.appending(path: "commondir")
        let directory: URL
        if fileManager.fileExists(atPath: common.path) {
            guard let text = try? String(contentsOf: common, encoding: .utf8),
                  let resolved = resolvedPath(text, relativeTo: gitDirectory) else { return nil }
            directory = resolved
        } else {
            directory = gitDirectory
        }
        var directoryFlag: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &directoryFlag),
              directoryFlag.boolValue else { return nil }
        return directory
    }

    static func resolvedPath(_ text: String, relativeTo directory: URL) -> URL? {
        let path = text.trimmingCharacters(in: .newlines)
        guard !path.isEmpty else { return nil }
        return canonical(URL(fileURLWithPath: path, relativeTo: directory))
    }
}
