import Foundation

/// Read-only receipt for the original frontend/backend and all children known before sleep.
/// An unreadable or incomplete tree cannot yield a full-stop receipt.
public struct NativeProcessSleepProof: Sendable {
    private let tree: NativeProcessDescendantInventory.Snapshot

    /// Only for a freshly launched, exclusively owned stdio helper, never an attached runtime.
    public static func captureLaunchedProcess(processIdentifier: Int32) -> Self? {
        guard let root = CodexManagedProcessIdentity.capture(processIdentifier) else { return nil }
        return Self(tree: NativeProcessDescendantInventory.capture(root: root))
    }

    /// Keep earlier identities too: an exited parent must not hide a previously bound child.
    public func includingCurrentDescendants() -> Self {
        let current = NativeProcessDescendantInventory.capture(root: tree.root)
        let additional = current.descendants.filter { candidate in
            !tree.descendants.contains { $0 == candidate }
        }
        return Self(tree: .init(
            root: tree.root, descendants: tree.descendants + additional,
            isComplete: tree.isComplete && current.isComplete,
        ))
    }

    /// Abort a dedicated short-lived helper. TERM handlers could fork after the final inventory;
    /// this path freezes and kills the bound tree instead. Retained runtimes use the regular stop.
    public func stopLaunchedProcess() async -> Bool {
        await NativeProcessTermination.stopLaunchedProcess(tree)
    }

    public static func capture(processIdentifier: Int32, expectedRevision: String) -> Self? {
        guard let root = CodexManagedProcessIdentity.capture(processIdentifier),
              NativeProcessRevision.identifier(for: root) == expectedRevision else { return nil }
        let tree = NativeProcessDescendantInventory.capture(root: root)
        guard tree.isComplete, CodexManagedProcessIdentity.capture(processIdentifier) == root else { return nil }
        return Self(tree: tree)
    }

    public var hasEnded: Bool {
        NativeProcessDescendantTermination.isGone(tree.root)
            && tree.descendants.allSatisfy { NativeProcessDescendantTermination.isGone($0.process.identity) }
    }
}

public extension CodexManagedAppServer {
    /// Existing owner/generation only. Does not discover, attach or create a backend.
    func stopForSleep(
        expected: CodexServerProcessObservation, authorize: @escaping @Sendable () async throws -> Bool,
    ) async -> Bool {
        guard await (try? authorize()) == true,
              await observeExistingProcess() == expected, expected.state == .observed,
              let identity = expected.identity,
              let root = CodexManagedProcessIdentity.capture(identity.processIdentifier),
              root.seconds == identity.seconds, root.microseconds == identity.microseconds,
              let proof = NativeProcessSleepProof.capture(
                  processIdentifier: root.pid, expectedRevision: NativeProcessRevision.identifier(for: root),
              ) else { return false }
        let original: @Sendable () async throws -> Bool = {
            guard try await authorize() else { return false }
            return await self.authorizesSleepStop(expected, root: root)
        }
        let ended = await stop(expectedRevision: expected.revision, authorizeAfterRootExit: true, authorize: original)
        return await (try? authorize()) == true && ended && proof.hasEnded
    }
}
