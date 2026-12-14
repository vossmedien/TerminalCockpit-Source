import Darwin
import Foundation

struct CodexManagedProcessIdentity: Codable, Equatable, Sendable {
    static let unlinkedPrefix = "unlinked:"

    let pid: Int32
    let seconds: UInt64
    let microseconds: UInt64
    let executable: String

    static func capture(_ pid: Int32) -> Self? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        guard let executable = resolvedExecutable(pid: pid, info: info) else { return nil }
        return Self(
            pid: pid,
            seconds: info.pbi_start_tvsec,
            microseconds: info.pbi_start_tvusec,
            executable: executable,
        )
    }

    /// Resolves the live executable path via `proc_pidpath`. When an in-place binary update
    /// (`agy`, `claude`, `codex`) unlinked the running executable's vnode, macOS returns `ENOENT`
    /// while the process is still alive under our UID; fall back to the kernel's `pbi_name`/`pbi_comm`
    /// under a non-path `unlinked:` prefix so path-exact server checks stay fail-closed while
    /// `NativeProcessRevision` and process-identity checks remain usable.
    private static func resolvedExecutable(pid: Int32, info: proc_bsdinfo) -> String? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        errno = 0
        if proc_pidpath(pid, &path, UInt32(path.count)) > 0 {
            let bytes = path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return String(bytes: bytes, encoding: .utf8)
        }
        guard errno == ENOENT, info.pbi_uid == getuid(), info.pbi_status != UInt32(SZOMB),
              let fallback = unlinkedProcessName(from: info) else { return nil }
        return Self.unlinkedPrefix + fallback
    }

    private static func unlinkedProcessName(from info: proc_bsdinfo) -> String? {
        let name = utf8Prefix(of: info.pbi_name)
        let candidate = name.isEmpty ? utf8Prefix(of: info.pbi_comm) : name
        guard !candidate.isEmpty else { return nil }
        // Keep the fallback free of path separators so `URL(fileURLWithPath:).lastPathComponent`
        // can never match an executable basename such as `codex`.
        return candidate.replacingOccurrences(of: "/", with: "_")
    }

    private static func utf8Prefix(of buffer: some Any) -> String {
        withUnsafeBytes(of: buffer) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(bytes: bytes, encoding: .utf8) ?? ""
        }
    }

    /// The recorded process has ended: no process has its PID, or the one that has it now started at
    /// another time. An unreadable process (another user's, `EPERM`) proves nothing.
    static func isGone(_ recorded: Self) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        errno = 0
        guard proc_pidinfo(recorded.pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return errno == ESRCH }
        return info.pbi_start_tvsec != recorded.seconds || info.pbi_start_tvusec != recorded.microseconds
    }

    func signal(_ value: Int32) {
        guard Self.capture(pid) == self else { return }
        kill(pid, value)
    }

    func signalPTY(_ value: Int32) {
        guard Self.capture(pid) == self else { return }
        if getpgid(pid) == pid {
            guard Self.capture(pid) == self else { return }
            kill(-pid, value)
        } else {
            signal(value)
        }
    }
}
