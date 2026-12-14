import CoreDomain
import Darwin
import Foundation
import ReleaseChannelFeature

/// The build command of one candidate as leader of its own process group, so stopping it reaches the
/// whole build and never another process.
enum ReleaseBuildProcess {
    static func spawn(command: String, directory: String, log: Int32, environment: [String: String]) throws
        -> pid_t {
        var attributes: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        posix_spawnattr_init(&attributes)
        posix_spawn_file_actions_init(&actions)
        defer {
            posix_spawnattr_destroy(&attributes)
            posix_spawn_file_actions_destroy(&actions)
        }
        // Default dispositions and an empty mask, so SIGTERM reaches the build whatever this process ignores.
        var none = sigset_t()
        var all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK),
        )
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawn_file_actions_addchdir(&actions, directory)
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, log, 1)
        posix_spawn_file_actions_adddup2(&actions, log, 2)
        let argv = ["/bin/zsh", "-c", command].map { strdup($0) }
        let envp = environment.map { strdup("\($0.key)=\($0.value)") }
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, "/bin/zsh", &actions, &attributes, argv + [nil], envp + [nil])
        guard status == 0 else { throw ReleaseChannelError.git("Build nicht startbar (\(status))") }
        return pid
    }

    /// Waits for and reaps the build; once `shouldStop` turns true, its process group gets SIGTERM and,
    /// after `grace`, SIGKILL. Returns the exit status, or 128 + signal like a shell.
    static func wait(_ pid: pid_t, grace: TimeInterval = 10, shouldStop: () -> Bool) -> Int32 {
        var status: Int32 = 0
        var lastCheck = Date.distantPast
        var killAt: Date?
        while true {
            let reaped = waitpid(pid, &status, WNOHANG)
            if reaped == pid {
                break
            }
            guard reaped == 0 || errno == EINTR else { return 127 }
            if let deadline = killAt {
                if Date() >= deadline {
                    killpg(pid, SIGKILL)
                }
            } else if Date().timeIntervalSince(lastCheck) >= 2 {
                lastCheck = Date()
                if shouldStop() {
                    killpg(pid, SIGTERM)
                    killAt = Date().addingTimeInterval(grace)
                }
            }
            usleep(200_000)
        }
        // Children that outlive the stopped leader keep the group; they end before the worktree goes.
        if killAt != nil {
            for _ in 0 ..< 50 where killpg(pid, SIGKILL) == 0 {
                usleep(100_000)
            }
        }
        return status & 0x7F == 0 ? (status >> 8) & 0xFF : 128 + (status & 0x7F)
    }

    /// SIGTERM to the group `pid` leads, SIGKILL after `grace`. A pid that does not lead its own group
    /// (ended, or reused by another process) is left alone. Returns whether the group is gone.
    @discardableResult
    static func terminateGroup(_ pid: pid_t, grace: TimeInterval = 10) -> Bool {
        guard pid > 1, getpgid(pid) == pid else { return true }
        killpg(pid, SIGTERM)
        let deadline = Date().addingTimeInterval(grace)
        while Date() < deadline {
            if killpg(pid, 0) != 0 {
                return true
            }
            usleep(100_000)
        }
        killpg(pid, SIGKILL)
        usleep(200_000)
        return killpg(pid, 0) != 0
    }
}
