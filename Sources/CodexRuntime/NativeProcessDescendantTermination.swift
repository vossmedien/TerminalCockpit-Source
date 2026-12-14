import Darwin
import Foundation

enum NativeProcessDescendantTermination {
    /// No process-group signal: a PGID can contain processes not proven to belong to this root.
    /// Host authority binds the live root. Once that root has ended, the host stops listing it, so
    /// the descendants captured under its authority continue only on their own exact identity.
    static func stop(
        _ snapshot: NativeProcessDescendantInventory.Snapshot,
        authorizeAfterRootExit: Bool = false,
        authorize: @escaping @Sendable () async throws -> Bool,
    ) async -> Bool {
        var complete = snapshot.isComplete
        var signalled: [NativeProcessDescendantInventory.Descendant] = []
        for descendant in snapshot.descendants.reversed() {
            if isGone(descendant.process.identity) {
                continue
            }
            guard await isAuthorizedOrEnded(snapshot.root, strict: authorizeAfterRootExit, authorize: authorize)
            else { return false }
            let current = isGone(snapshot.root)
                ? descendant.isCurrentAfterTerm(read: NativeProcessDescendantInventory.Process.capture, isGone: isGone)
                : descendant.isCurrent(read: NativeProcessDescendantInventory.Process.capture)
            guard current else {
                complete = false
                continue
            }
            let identity = descendant.process.identity
            identity.signal(SIGTERM)
            signalled.append(descendant)
        }
        _ = await waitUntilGone(signalled.map(\.process.identity), attempts: 80)
        for descendant in signalled where !isGone(descendant.process.identity) {
            guard await isAuthorizedOrEnded(snapshot.root, strict: authorizeAfterRootExit, authorize: authorize)
            else { return false }
            guard descendant.isCurrentAfterTerm(
                read: NativeProcessDescendantInventory.Process.capture, isGone: isGone,
            ) else {
                complete = false
                continue
            }
            descendant.process.identity.signal(SIGKILL)
        }
        let gone = await waitUntilGone(snapshot.descendants.map(\.process.identity), attempts: 40)
        return complete && gone
    }

    private static func isAuthorizedOrEnded(
        _ root: CodexManagedProcessIdentity, strict: Bool, authorize: @Sendable () async throws -> Bool,
    ) async -> Bool {
        if isGone(root), !strict {
            return true
        }
        do {
            guard try await authorize() else { return false }
            return strict && isGone(root) || CodexManagedProcessIdentity.capture(root.pid) == root
        } catch { return false }
    }

    static func waitUntilGone(_ identities: [CodexManagedProcessIdentity], attempts: Int) async -> Bool {
        for _ in 0 ..< attempts {
            if identities.allSatisfy(isGone) {
                return true
            }
            do { try await Task.sleep(for: .milliseconds(25)) }
            catch { return false }
        }
        return identities.allSatisfy(isGone)
    }

    /// An exec change or unreadable executable is not proof of termination. PID reuse is.
    static func isGone(_ identity: CodexManagedProcessIdentity) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        errno = 0
        guard proc_pidinfo(identity.pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            return errno == ESRCH
        }
        return info.pbi_start_tvsec != identity.seconds || info.pbi_start_tvusec != identity.microseconds
            || info.pbi_status == UInt32(SZOMB)
    }
}
