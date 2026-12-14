import Darwin
import Foundation

/// File I/O of the worker tools (TC#122): reads and writes the shim and the startup blocks. `sync` is
/// the entry from the main actor and runs the whole write detached; the other helpers are synchronous
/// and only run inside it (or in tests).
enum CockpitWorkerToolFiles {
    /// Locates `gh` and writes the shim and startup blocks off the main actor; nil without `gh`.
    static func sync(homes: [URL], shimDirectory: URL) async -> CockpitGitHubCLIAccess.Outcome? {
        await Task.detached(priority: .utility) { () -> CockpitGitHubCLIAccess.Outcome? in
            guard let executable = CockpitGitHubCLIAccess.locateExecutable() else { return nil }
            let layout = CockpitGitHubCLIAccess.Layout(
                shimDirectory: shimDirectory, userHome: CockpitGitHubCLIAccess.userHome(), executable: executable,
            )
            return CockpitGitHubCLIAccess.sync(homes: homes, layout: layout)
        }.value
    }

    static func isExecutable(_ path: String) -> Bool {
        access(path, X_OK) == 0
    }

    /// A directory at `url` (a link counts by its target).
    static func isDirectory(_ url: URL) -> Bool {
        var info = stat()
        return stat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// The file's text; empty when nothing is there.
    static func readIfPresent(_ file: URL) throws -> String {
        var info = stat()
        guard stat(file.path, &info) == 0 else { return "" }
        return try String(contentsOf: file, encoding: .utf8)
    }

    /// Atomic replace only when the content or the permissions differ; true when it wrote.
    static func write(_ text: String, to file: URL, permissions: Int) throws -> Bool {
        let data = Data(text.utf8)
        let current = try? Data(contentsOf: file)
        var info = stat()
        let mode = lstat(file.path, &info) == 0 ? Int(info.st_mode & 0o7777) : nil
        if current == data, mode == permissions {
            return false
        }
        try createDirectories(file.deletingLastPathComponent())
        if current != data {
            try data.write(to: file, options: .atomic)
        }
        guard chmod(file.path, mode_t(permissions)) == 0 else { throw posixError() }
        return true
    }

    /// `mkdir -p`: every missing folder up to `directory`, an existing one is fine.
    private static func createDirectories(_ directory: URL) throws {
        var path = ""
        for component in directory.standardizedFileURL.pathComponents where component != "/" {
            path += "/" + component
            guard mkdir(path, 0o777) == 0 || errno == EEXIST else { throw posixError() }
        }
        guard isDirectory(directory) else { throw POSIXError(.ENOTDIR) }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
