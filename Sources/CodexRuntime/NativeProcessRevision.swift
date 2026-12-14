import CryptoKit
import Darwin
import Foundation

/// Read-only native process evidence, shared by Codex and alternative CLI dispatch targets.
/// A recreated UI object or reused PID must not inherit the previous process's send receipts.
public enum NativeProcessRevision {
    /// Used only for an unsent-launch recovery, never as a periodic status poll. Incomplete reads fail closed.
    public static func isPresent(_ revision: String, launchWindow: ClosedRange<Date>? = nil) async throws -> Bool {
        try await Task.detached {
            let required = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0)
            guard required > 0, required < 65536 else { throw CocoaError(.fileReadUnknown) }
            var pids = [Int32](repeating: 0, count: Int(required) / MemoryLayout<Int32>.size + 32)
            let bytes = pids.withUnsafeMutableBytes {
                proc_listpids(UInt32(PROC_UID_ONLY), getuid(), $0.baseAddress, Int32($0.count))
            }
            guard bytes > 0, Int(bytes) < pids.count * MemoryLayout<Int32>.size,
                  bytes % Int32(MemoryLayout<Int32>.size) == 0 else { throw CocoaError(.fileReadUnknown) }
            var hasUnresolvedCandidate = false
            for pid in pids.prefix(Int(bytes) / MemoryLayout<Int32>.size) where pid > 0 {
                if let identity = CodexManagedProcessIdentity.capture(pid) {
                    if identifier(for: identity) == revision {
                        return true
                    }
                    // A process whose binary was unlinked after its revision was captured cannot be
                    // ruled out against a pre-unlink path hash: fail closed within the launch window.
                    if identity.executable.hasPrefix(CodexManagedProcessIdentity.unlinkedPrefix) {
                        let birth = Date(
                            timeIntervalSince1970: TimeInterval(identity.seconds)
                                + TimeInterval(identity.microseconds) / 1_000_000,
                        )
                        if launchWindow?.contains(birth) ?? true {
                            hasUnresolvedCandidate = true
                        }
                    }
                } else {
                    // App swaps can leave unrelated old helpers with no resolvable executable
                    // path. A kernel birth outside this fresh launch's durable window cannot
                    // match its runtime. Unreadable candidates inside the window still fail closed.
                    if let launchWindow, let birth = nativeBirth(pid), !launchWindow.contains(birth) {
                        continue
                    }
                    if kill(pid, 0) == 0 || errno != ESRCH {
                        hasUnresolvedCandidate = true
                    }
                }
            }
            if hasUnresolvedCandidate {
                throw CocoaError(.fileReadUnknown)
            }
            return false
        }.value
    }

    private static func nativeBirth(_ pid: Int32) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec)
            + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
    }

    public static func capture(processIdentifier: Int32) async -> String? {
        await Task.detached {
            guard let identity = CodexManagedProcessIdentity.capture(processIdentifier) else { return nil }
            return identifier(for: identity)
        }.value
    }

    static func identifier(for identity: CodexManagedProcessIdentity) -> String {
        let fields = [
            String(identity.pid),
            String(identity.seconds),
            String(identity.microseconds),
            identity.executable,
        ]
        let bytes = Data(fields.joined(separator: "\0").utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return "native-process-" + digest
    }
}
