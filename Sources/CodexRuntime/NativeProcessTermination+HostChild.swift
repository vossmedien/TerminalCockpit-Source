import Darwin
import Foundation

public extension NativeProcessTermination {
    /// A listed child whose executable path is gone (an update replaced the Xcode Python of an API console,
    /// 30.10.2026) gives no identity, and four finished workers never closed. Its start time still binds it,
    /// and the host, whose listed PID was not reused, signals its whole group. The tree is taken first, so
    /// what left the group or outlived the root ends on its own identity and an unknown branch stays a failure.
    static func stopHostChild(
        _ pid: Int32, attempts: Int = 80, interval: Duration = .milliseconds(50),
        lookup: @escaping @Sendable () async throws -> Int32?, send: @Sendable (Int32) async throws -> Void,
    ) async throws -> Bool {
        guard let root = bornProcess(pid) else { return try await HostExitSettling.isReleased(lookup: lookup) }
        let tree = NativeProcessDescendantInventory.discover(
            root: root.identity, children: NativeProcessDescendantInventory.childIdentifiers,
            read: { $0 == pid ? root : NativeProcessDescendantInventory.Process.capture($0) },
        )
        guard try await HostExitSettling.stopListedChild(
            pid, attempts: attempts, interval: interval, lookup: lookup, send: send,
        ) else { return false }
        let stopped = await NativeProcessDescendantTermination.stop(tree) { false }
        return tree.isComplete && stopped
    }

    private static func bornProcess(_ pid: Int32) -> NativeProcessDescendantInventory.Process? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              let parent = Int32(exactly: info.pbi_ppid), let group = Int32(exactly: info.pbi_pgid) else { return nil }
        let identity = CodexManagedProcessIdentity(
            pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec, executable: "",
        )
        return .init(identity: identity, parentIdentifier: parent, groupIdentifier: group)
    }
}
