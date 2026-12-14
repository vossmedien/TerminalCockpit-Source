import Darwin
import Foundation

public extension CodexSessionServerPolicy {
    /// A start aborted before its receipt leaves token and configuration that `retainedProcessState`
    /// keeps `unknown` for good (6a8ae434, 1a54eb11: 20.10.). Without a host process for the scope,
    /// without a receipt and without any process of this user naming its token file, no backend of
    /// that scope runs. Read-only; any doubt answers false.
    static func unrecordedStartEnded(
        scope: String, lookup: @Sendable (String) async throws -> Int32?,
    ) async -> Bool {
        await unrecordedStartEnded(scope: scope, root: nil, lookup: lookup)
    }
}

extension CodexSessionServerPolicy {
    static func unrecordedStartEnded(
        scope: String, root: URL?, lookup: @Sendable (String) async throws -> Int32?,
    ) async -> Bool {
        do {
            let key = CodexPersistentServerStore.runtimeIdentifier(scope: scope)
            guard try await HostExitSettling.processIdentifier(lookup: { try await lookup(key) }) == nil
            else { return false }
            let store = try CodexPersistentServerStore(scope: scope, root: root, createDirectory: false)
            // A start waiting for host admission holds the controller lock before any process exists;
            // a held or missing lock proves nothing.
            guard let controller = try store.lockExistingController() else { return false }
            defer {
                flock(controller, LOCK_UN); close(controller)
            }
            guard try store.record() == nil else { return false }
            return CodexProcessArguments.noProcess(naming: store.tokenURL.path)
        } catch { return false }
    }
}

enum CodexProcessArguments {
    /// True only when every live, non-zombie process of this user was read and none passes `path`.
    static func noProcess(naming path: String) -> Bool {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return false }
        var pids = [Int32](repeating: 0, count: Int(capacity) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0, Int(count) < pids.count else { return false }
        for pid in pids.prefix(Int(count)) where pid > 0 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            // A process gone between listing and reading cannot run the backend.
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { continue }
            guard info.pbi_uid == getuid(), info.pbi_status != SZOMB else { continue }
            guard let arguments = arguments(pid) else {
                if kill(pid, 0) != 0, errno == ESRCH {
                    continue
                }
                return false
            }
            if arguments.contains(path) {
                return false
            }
        }
        return true
    }

    static func arguments(_ pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size, size <= 1024 * 1024 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, u_int(mib.count), &bytes, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size, size <= bytes.count else { return nil }
        return decode(Array(bytes.prefix(size)))
    }

    /// `KERN_PROCARGS2`: argc, the executable path, padding, then argc strings.
    static func decode(_ bytes: [UInt8]) -> [String]? {
        guard bytes.count > MemoryLayout<Int32>.size else { return nil }
        let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard count > 0, Int(count) <= bytes.count else { return nil }
        var cursor = MemoryLayout<Int32>.size
        guard let end = bytes[cursor...].firstIndex(of: 0) else { return nil }
        cursor = end
        while cursor < bytes.count, bytes[cursor] == 0 {
            cursor += 1
        }
        var arguments: [String] = []
        for _ in 0 ..< count {
            guard cursor < bytes.count, let end = bytes[cursor...].firstIndex(of: 0) else { return nil }
            // A non-UTF-8 argument can never equal the UTF-8 token path it is compared with.
            arguments.append(String(bytes: bytes[cursor ..< end], encoding: .utf8) ?? "")
            cursor = end + 1
        }
        return arguments
    }
}
