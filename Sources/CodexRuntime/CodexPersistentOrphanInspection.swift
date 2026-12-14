import Darwin
import Foundation

/// Only explicit stop may adopt a host-owned server whose private receipt disappeared.
/// Missing/foreign argv or account environment never grants authority; no endpoint is recreated.
enum CodexPersistentOrphanInspection {
    static func identity(
        pid: Int32, store: CodexPersistentServerStore, profile: CodexRuntimeProfile,
    ) -> CodexManagedProcessIdentity? {
        guard let identity = CodexManagedProcessIdentity.capture(pid),
              URL(fileURLWithPath: identity.executable).lastPathComponent == "codex",
              let invocation = invocation(pid),
              matches(
                  arguments: invocation.arguments,
                  environment: invocation.environment,
                  store: store,
                  profile: profile,
              ),
              CodexManagedProcessIdentity.capture(pid) == identity else { return nil }
        return identity
    }

    static func matches(
        arguments: [String], environment: [String: String],
        store: CodexPersistentServerStore, profile: CodexRuntimeProfile,
    ) -> Bool {
        guard arguments.count > 1,
              URL(fileURLWithPath: arguments[0]).lastPathComponent == "codex", arguments[1] == "app-server",
              option("--listen", in: arguments) == "ws://127.0.0.1:0",
              option("--ws-auth", in: arguments) == "capability-token",
              option("--ws-token-file", in: arguments) == store.tokenURL.path,
              environment["CODEX_HOME"] == profile.homeDirectory.path else { return false }
        return profile.overridesSQLiteDirectory
            ? environment["CODEX_SQLITE_HOME"] == profile.sqliteDirectory.path
            : environment["CODEX_SQLITE_HOME"] == nil
    }

    private static func option(_ name: String, in arguments: [String]) -> String? {
        let indices = arguments.indices.filter { arguments[$0] == name || arguments[$0].hasPrefix(name + "=") }
        guard indices.count == 1, let index = indices.first else { return nil }
        if arguments[index] == name {
            return index + 1 < arguments.count ? arguments[index + 1] : nil
        }
        return String(arguments[index].dropFirst(name.count + 1))
    }

    private static func invocation(_ pid: Int32) -> (arguments: [String], environment: [String: String])? {
        var owner = proc_bsdinfo()
        let ownerSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &owner, ownerSize) == ownerSize,
              owner.pbi_uid == getuid() else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size, size <= 1024 * 1024 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, u_int(mib.count), &bytes, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size, size <= bytes.count else { return nil }
        return decodeInvocation(Array(bytes.prefix(size)))
    }

    static func decodeInvocation(_ bytes: [UInt8]) -> (arguments: [String], environment: [String: String])? {
        let size = bytes.count
        guard size > MemoryLayout<Int32>.size else { return nil }
        let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard count > 0, count <= size else { return nil }
        var cursor = MemoryLayout<Int32>.size
        guard readString(bytes, limit: size, cursor: &cursor) != nil else { return nil }
        while cursor < size, bytes[cursor] == 0 {
            cursor += 1
        }
        var arguments: [String] = []
        for _ in 0 ..< count {
            guard let value = readString(bytes, limit: size, cursor: &cursor) else { return nil }
            arguments.append(value)
        }
        guard let environment = accountEnvironment(bytes, cursor: &cursor) else { return nil }
        return (arguments, environment)
    }

    private static func accountEnvironment(_ bytes: [UInt8], cursor: inout Int) -> [String: String]? {
        let size = bytes.count
        // Retain only account paths. No token, credential or unrelated environment escapes this read.
        var environment: [String: String] = [:]
        while cursor < size, bytes[cursor] != 0 {
            guard let value = readString(bytes, limit: size, cursor: &cursor) else { return nil }
            let fields = value.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2 else { return nil }
            let key = String(fields[0])
            if key == "CODEX_HOME" || key == "CODEX_SQLITE_HOME" {
                guard environment.updateValue(String(fields[1]), forKey: key) == nil else { return nil }
            }
        }
        return environment
    }

    private static func readString(_ bytes: [UInt8], limit: Int, cursor: inout Int) -> String? {
        guard cursor < limit, let end = bytes[cursor ..< limit].firstIndex(of: 0),
              let value = String(bytes: bytes[cursor ..< end], encoding: .utf8) else { return nil }
        cursor = end + 1
        return value
    }
}
