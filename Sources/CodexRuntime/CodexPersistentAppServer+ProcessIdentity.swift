import Foundation

extension CodexPersistentAppServer {
    func processIdentity(
        for lease: CodexServerProcessLease,
        executable: URL,
    ) async throws -> CodexManagedProcessIdentity {
        guard let initial = CodexManagedProcessIdentity.capture(lease.processIdentifier) else {
            throw CodexManagedServerError.unavailable
        }
        let path = executable.resolvingSymlinksInPath().path
        // The host starts its own tiny exec launcher. A fresh PID may not have replaced
        // that launcher yet; wait only for this same native start time, never a reused PID.
        for _ in 0 ..< (lease.reattached ? 1 : 100) {
            try Task.checkCancellation()
            guard let current = CodexManagedProcessIdentity.capture(initial.pid),
                  current.seconds == initial.seconds, current.microseconds == initial.microseconds else {
                throw CodexManagedServerError.unavailable
            }
            if current.executable == path {
                return current
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CodexManagedServerError.unavailable
    }
}
