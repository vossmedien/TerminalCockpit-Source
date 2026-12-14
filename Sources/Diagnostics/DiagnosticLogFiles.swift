import Foundation

/// The rotating JSON-lines files of one diagnostics directory: `events.jsonl` plus at most
/// `maximumArchives` archives `events.N.jsonl`, each file at most `maximumFileBytes`. Synchronous
/// and not thread-safe: the owner confines it (the `DiagnosticStore` actor, the stall monitor's queue).
struct DiagnosticLogFiles {
    let directory: URL
    let maximumFileBytes: Int
    let maximumArchives: Int

    init(directory: URL, maximumFileBytes: Int, maximumArchives: Int) throws {
        self.directory = directory
        self.maximumFileBytes = max(4096, maximumFileBytes)
        self.maximumArchives = max(1, maximumArchives)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    var currentURL: URL {
        directory.appending(path: "events.jsonl")
    }

    /// Archives oldest first, then the current file.
    var urlsOldestFirst: [URL] {
        (1 ... maximumArchives).reversed().map(archiveURL) + [currentURL]
    }

    /// Appends one line (`line` carries its own newline), rotating first when it would overflow.
    func append(line: Data) throws {
        if currentSize + line.count > maximumFileBytes {
            try rotate()
        }
        let url = currentURL
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data().write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
    }
}

private extension DiagnosticLogFiles {
    var currentSize: Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: currentURL.path)
        return attributes?[.size] as? Int ?? 0
    }

    func archiveURL(_ index: Int) -> URL {
        directory.appending(path: "events.\(index).jsonl")
    }

    func rotate() throws {
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: archiveURL(maximumArchives))
        if maximumArchives > 1 {
            for index in stride(from: maximumArchives - 1, through: 1, by: -1) {
                let source = archiveURL(index)
                guard fileManager.fileExists(atPath: source.path) else { continue }
                try fileManager.moveItem(at: source, to: archiveURL(index + 1))
            }
        }
        if fileManager.fileExists(atPath: currentURL.path) {
            try fileManager.moveItem(at: currentURL, to: archiveURL(1))
        }
    }
}
