import Darwin
import Foundation

/// Explicit closure of a retained CLI. Caller authority binds the host key to this PID;
/// native PID/start/executable evidence binds every signal to this process generation.
public enum NativeProcessTermination {
    static func stopLaunchedProcess(_ original: NativeProcessDescendantInventory.Snapshot) async -> Bool {
        // Unstructured cleanup survives cancellation of the request/start that triggered it.
        await Task.detached {
            // A child that just ended is a zombie until its parent reaps it, and a frozen parent never
            // does, which read as an unknown branch on a loaded host. So the parent gets a bounded
            // moment to reap, unfrozen. A parent that never reaps stays incomplete.
            for attempt in 0 ..< 3 {
                if attempt > 0 {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                await NativeProcessDescendantInventory.waitUntilReaped(original.root.pid, attempts: 8)
                if let stopped = await freezeAndKill(original) {
                    return stopped
                }
            }
            return false
        }.value
    }

    /// `nil`: the tree could not be frozen whole and runs on, thawed.
    private static func freezeAndKill(_ original: NativeProcessDescendantInventory.Snapshot) async -> Bool? {
        var resumedOnFailure: [CodexManagedProcessIdentity] = []
        defer {
            for identity in resumedOnFailure.reversed() {
                identity.signal(SIGCONT)
            }
        }
        guard freeze(original.root, resume: &resumedOnFailure) else {
            // Known orphans can still be ended by their original ancestry/identity, but a
            // root lost before the final inventory can have hidden later children: unknown.
            _ = await NativeProcessDescendantTermination.stop(original, authorize: { true })
            return false
        }
        guard let frozen = await freezeDescendants(original, resume: &resumedOnFailure) else { return nil }
        let continuous = original.descendants.allSatisfy { earlier in
            frozen.descendants.contains { $0 == earlier }
        }
        let stopped = await killFrozenTree(frozen)
        let earlierStopped = await NativeProcessDescendantTermination.stop(original, authorize: { true })
        return original.isComplete && continuous && stopped && earlierStopped
    }

    private static func freeze(
        _ identity: CodexManagedProcessIdentity, resume: inout [CodexManagedProcessIdentity],
    ) -> Bool {
        guard let status = status(identity) else { return false }
        if status == UInt32(SSTOP) {
            return true
        }
        guard status != UInt32(SZOMB), CodexManagedProcessIdentity.capture(identity.pid) == identity,
              kill(identity.pid, SIGSTOP) == 0 else { return false }
        resume.append(identity)
        return true
    }

    private static func status(_ identity: CodexManagedProcessIdentity) -> UInt32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(identity.pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_start_tvsec == identity.seconds, info.pbi_start_tvusec == identity.microseconds,
              CodexManagedProcessIdentity.capture(identity.pid) == identity else { return nil }
        return info.pbi_status
    }

    private static func freezeDescendants(
        _ original: NativeProcessDescendantInventory.Snapshot, resume: inout [CodexManagedProcessIdentity],
    ) async -> NativeProcessDescendantInventory.Snapshot? {
        let root = original.root
        // Bounded closure, not a monitor: each frozen parent can no longer create a late child.
        for _ in 0 ..< 4 {
            let tree = NativeProcessDescendantInventory.capture(root: root)
            guard tree.isComplete else { return nil }
            for descendant in tree.descendants {
                guard !original.descendants.contains(where: {
                    $0.process.identity.pid == descendant.process.identity.pid
                        && $0.process.identity != descendant.process.identity
                }) else { return nil }
                guard descendant.isCurrent(read: NativeProcessDescendantInventory.Process.capture),
                      freeze(descendant.process.identity, resume: &resume) else { return nil }
            }
            let identities = [root] + tree.descendants.map(\.process.identity)
            for _ in 0 ..< 8 where !identities.allSatisfy({ status($0) == UInt32(SSTOP) }) {
                try? await Task.sleep(for: .milliseconds(25))
            }
            let closed = NativeProcessDescendantInventory.capture(root: root)
            if closed.isComplete, closed.descendants == tree.descendants,
               identities.allSatisfy({ status($0) == UInt32(SSTOP) }) {
                return closed
            }
        }
        return nil
    }

    private static func killFrozenTree(_ tree: NativeProcessDescendantInventory.Snapshot) async -> Bool {
        for descendant in tree.descendants.reversed() {
            guard status(descendant.process.identity) == UInt32(SSTOP),
                  descendant.isCurrent(read: NativeProcessDescendantInventory.Process.capture) else { return false }
            descendant.process.identity.signal(SIGKILL)
        }
        guard status(tree.root) == UInt32(SSTOP) else { return false }
        tree.root.signal(SIGKILL)
        return await NativeProcessDescendantTermination.waitUntilGone(
            [tree.root] + tree.descendants.map(\.process.identity), attempts: 40,
        )
    }

    public static func stop(
        processIdentifier: Int32, expectedRevision: String,
        authorizeAfterRootExit: Bool = false,
        authorize: @escaping @Sendable () async throws -> Bool,
    ) async -> Bool {
        await Task.detached {
            guard processIdentifier > 1, let identity = CodexManagedProcessIdentity.capture(processIdentifier),
                  NativeProcessRevision.identifier(for: identity) == expectedRevision else { return false }
            do {
                guard try await authorize(), CodexManagedProcessIdentity.capture(processIdentifier) == identity
                else { return false }
                let childrenStopped = await stopChildren(identity, strict: authorizeAfterRootExit, authorize: authorize)
                // An already-ended root needs no further signal, so a host that has meanwhile
                // reaped it (and no longer authorizes its PID) cannot turn that exit into a failure.
                // The root can also end on its own right after this check; a refused authority
                // then only withholds the signal and still reports that exact exit.
                if NativeProcessDescendantTermination.isGone(identity) {
                    return childrenStopped
                }
                guard try await authorize(), CodexManagedProcessIdentity.capture(processIdentifier) == identity
                else { return NativeProcessDescendantTermination.isGone(identity) && childrenStopped }
                identity.signal(SIGTERM)
                if await waitUntilGone(identity, attempts: 80) {
                    return childrenStopped
                }
                guard try await authorize(), CodexManagedProcessIdentity.capture(processIdentifier) == identity
                else { return NativeProcessDescendantTermination.isGone(identity) && childrenStopped }
                identity.signal(SIGKILL)
                let parentStopped = await waitUntilGone(identity, attempts: 40)
                return parentStopped && childrenStopped
            } catch { return false }
        }.value
    }

    private static func stopChildren(
        _ identity: CodexManagedProcessIdentity, strict: Bool,
        authorize: @escaping @Sendable () async throws -> Bool,
    ) async -> Bool {
        let captured = NativeProcessDescendantInventory.capture(root: identity)
        let childrenStopped = await NativeProcessDescendantTermination.stop(
            captured, authorizeAfterRootExit: strict, authorize: authorize,
        )
        guard !NativeProcessDescendantTermination.isGone(identity),
              CodexManagedProcessIdentity.capture(identity.pid) == identity else { return childrenStopped }
        // One bounded refresh catches jobs spawned during child termination; this is not a
        // monitoring loop. Unknown inventory never becomes a full-stop receipt.
        await NativeProcessDescendantInventory.waitUntilReaped(identity.pid, attempts: 40)
        // The root may itself have reaped its children and ended during that wait.
        guard !NativeProcessDescendantTermination.isGone(identity),
              CodexManagedProcessIdentity.capture(identity.pid) == identity else { return childrenStopped }
        let refreshed = NativeProcessDescendantInventory.capture(root: identity)
        guard !refreshed.descendants.isEmpty else { return childrenStopped && refreshed.isComplete }
        let refreshedStopped = await NativeProcessDescendantTermination.stop(
            refreshed, authorizeAfterRootExit: strict, authorize: authorize,
        )
        return childrenStopped && refreshedStopped
    }

    private static func waitUntilGone(_ identity: CodexManagedProcessIdentity, attempts: Int) async -> Bool {
        await NativeProcessDescendantTermination.waitUntilGone([identity], attempts: attempts)
    }
}
