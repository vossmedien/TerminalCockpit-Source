import Darwin

/// SwiftTerm starts a terminal with `forkpty` and `execve`, which hands the child every descriptor not
/// marked close-on-exec, and Foundation's `Pipe` marks neither end. A tile started while a pipe of
/// another process was open kept that pipe for its whole life: `claude -p` waited for the end of its
/// prompt and its reader for the end of its output (31.10.2026: every tile restored after a restart
/// held up to 55 of them, the coordinator stood still until the next restart).
enum TerminalDescriptorInheritance {
    /// Nothing a terminal runs needs a descriptor beyond its standard ones. Every `Process` and
    /// `posix_spawn` here passes its descriptors explicitly, so the mark changes only these forks.
    static func markAllCloseOnExec() {
        let process = getpid(), stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(process, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return logUnreadable() }
        // Room for what other threads open between the two calls.
        var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 32)
        let filled = proc_pidinfo(process, PROC_PIDLISTFDS, 0, &entries, Int32(entries.count * stride))
        guard filled > 0 else { return logUnreadable() }
        for entry in entries.prefix(Int(filled) / stride) where entry.proc_fd > STDERR_FILENO {
            let flags = fcntl(entry.proc_fd, F_GETFD)
            if flags >= 0, flags & FD_CLOEXEC == 0 {
                _ = fcntl(entry.proc_fd, F_SETFD, flags | FD_CLOEXEC)
            }
        }
    }

    private static func logUnreadable() {
        TerminalHostClient.logger.error("descriptor table unreadable: a terminal may inherit app pipes")
    }
}
