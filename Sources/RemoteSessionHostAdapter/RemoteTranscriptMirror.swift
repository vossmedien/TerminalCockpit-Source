import Foundation

/// Copies a remote session's own files here (ADR 0063): its transcript folder and task list, which
/// only the remote process writes (OpenCode: its tile folder with the goal file). The app keeps reading them locally as
/// before. `rsync` writes
/// each changed file under a temporary name and renames it, so a reader never sees half a file;
/// nothing here is deleted.
public struct RemoteTranscriptMirror: Sendable {
    public let site: RemoteHostSite
    private let runner: RemoteCommandRunner

    public init(site: RemoteHostSite) {
        self.site = site
        runner = RemoteCommandRunner(site: site)
    }

    /// Pulls each folder (an absolute path, the same on both Macs); a folder the session has not
    /// created yet is skipped.
    public func pull(_ folders: [String]) {
        for folder in folders {
            let path = folder.hasSuffix("/") ? folder : folder + "/"
            try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            _ = try? runner.run(
                "/usr/bin/rsync",
                [
                    "-a",
                    "-e",
                    "/usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=8",
                    "\(site.destination):\(Self.remotePath(path))",
                    path,
                ],
                label: "rsync",
            )
        }
    }

    /// Copies each folder there before a start (OpenCode's tile and account configuration, written
    /// here). Nothing there is deleted, a newer file there is kept (`--update`), and what the process
    /// there writes (goal file, `state/`) never goes back; a failed copy fails the start.
    public func push(_ folders: [String]) throws {
        for folder in folders where FileManager.default.fileExists(atPath: folder) {
            let path = folder.hasSuffix("/") ? folder : folder + "/"
            try runner.remote(#"mkdir -p "$1""#, [path])
            try runner.run(
                "/usr/bin/rsync",
                [
                    "-a",
                    "--update",
                    "--exclude=/goals.json",
                    "--exclude=/state/",
                    "-e",
                    "/usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=8",
                    path,
                    "\(site.destination):\(Self.remotePath(path))",
                ],
                label: "rsync",
            )
        }
    }

    /// The remote shell splits the path, so every character that is not plain is escaped.
    static func remotePath(_ path: String) -> String {
        path.unicodeScalars.map { scalar in
            let plain = scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "/._-".unicodeScalars
                .contains(scalar))
            return plain ? String(scalar) : "\\" + String(scalar)
        }.joined()
    }
}
