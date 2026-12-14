import CodexRuntime
import Darwin
import Foundation

/// File and process reads of the worktree retirement. Each runs detached from the main actor: the
/// file reads in `Task.detached`, `lsof` through the shared bounded runner (`CodexProcessExecutor`).
enum CockpitWorktreeRetirementFiles {
    /// Whether anything exists at `path` (a link counts by its target), read off the main actor.
    static func exists(_ path: String) async -> Bool {
        await Task.detached(priority: .utility) {
            var info = stat()
            return stat(path, &info) == 0
        }.value
    }

    /// Seconds since the last Git activity in the worktree, read off the main actor.
    static func quietFor(_ worktree: String, now: Date) async -> TimeInterval {
        await Task.detached(priority: .utility) { quietForNow(worktree, now: now) }.value
    }

    /// Working directories of every process of this user (`lsof`), already normalized; nil when `lsof`
    /// does not answer within 20 s, cannot start or prints nothing.
    static func processWorkingDirectories() async -> Set<String>? {
        guard let output = try? await CodexProcessExecutor().run(
            executable: URL(fileURLWithPath: "/usr/sbin/lsof"),
            arguments: ["-w", "-b", "-nP", "-a", "-u", String(getuid()), "-d", "cwd", "-Fn"],
            timeout: .seconds(20),
        ) else { return nil }
        // lsof exits 1 when it could not inspect some process; its listing is still complete for ours.
        guard !output.stdout.isEmpty else { return nil }
        let listing = String(bytes: output.stdout, encoding: .utf8) ?? ""
        return CockpitWorktreeRetirementPlan.parseWorkingDirectories(listing)
    }

    /// The worktree's index, HEAD and reflog in the shared Git directory; the folder's own date when
    /// those cannot be read. Synchronous: call it only off the main actor.
    static func quietForNow(_ worktree: String, now: Date) -> TimeInterval {
        let folder = URL(fileURLWithPath: worktree)
        var dates: [Date] = []
        if let marker = try? String(contentsOf: folder.appending(path: ".git"), encoding: .utf8),
           let line = marker.split(separator: "\n").first, line.hasPrefix("gitdir:") {
            let path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            let gitDirectory = URL(fileURLWithPath: path, relativeTo: folder).standardizedFileURL
            for name in ["index", "HEAD", "logs/HEAD"] {
                modified(gitDirectory.appending(path: name).path).map { dates.append($0) }
            }
        }
        if dates.isEmpty, let date = modified(worktree) {
            dates.append(date)
        }
        return dates.max().map { max(0, now.timeIntervalSince($0)) } ?? 0
    }

    /// Modification date of the item itself (a link is not followed), nil when it cannot be read.
    private static func modified(_ path: String) -> Date? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let time = info.st_mtimespec
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000)
    }
}
