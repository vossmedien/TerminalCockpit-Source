import Darwin
import Foundation

/// MCP helpers such as Computer Use's SkyComputerUseClient start `codex app-server` by name from
/// PATH and fail with -10005 "codex app-server exited before returning a response" when it is absent.
/// A private directory that holds only a `codex` symlink to the validated CLI lets them find exactly
/// that binary, whatever its own file name and whatever lies next to it.
enum CodexCLIAlias {
    static func directory(in parent: URL, executable: URL) throws -> URL {
        let directory = parent.appending(path: "cli", directoryHint: .isDirectory)
        guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST else {
            throw CodexManagedServerError.privateDirectory
        }
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o777 == 0o700
        else { throw CodexManagedServerError.privateDirectory }
        let alias = directory.appending(path: "codex")
        let target = executable.path
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: alias.path)) != target else {
            return directory
        }
        // Replace atomically so a helper never sees a missing or half-written alias.
        let temporary = directory.appending(path: ".codex-\(UUID().uuidString)")
        guard symlink(target, temporary.path) == 0 else { throw CodexManagedServerError.privateDirectory }
        guard rename(temporary.path, alias.path) == 0 else {
            unlink(temporary.path)
            throw CodexManagedServerError.privateDirectory
        }
        return directory
    }
}

extension CodexRuntimeProfile {
    /// Isolated environment for an app-server whose MCP helpers start `codex` by name.
    func appServerEnvironment(executable: URL, privateDirectory: URL) throws -> [String: String] {
        try isolatedEnvironment(
            cliAliasDirectory: CodexCLIAlias.directory(in: privateDirectory, executable: executable),
        )
    }
}
