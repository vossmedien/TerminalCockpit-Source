import CockpitInboxFeature
import CoreDomain
import Darwin
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature

extension CockpitWorkerPlacements {
    /// Live sessions in the main checkout other than the delegating lead (#194): a reported worker whose tile still
    /// works there holds no writer claim, and neither does a reopened or hand-started tile; each shares the
    /// checkout's index and HEAD all the same. A worker tile is named by its delegation, so it counts once.
    static func mainCheckoutOccupants(
        _ sessions: [WorkspaceSession], root: URL, parent: SessionID, live: (SessionID) -> Bool,
        delegation: (SessionID) -> String?,
    ) -> Set<String> {
        Set(sessions.filter { $0.id != parent && CockpitRootView.isInside($0.path, root.path) && live($0.id) }
            .map { delegation($0.id) ?? "session:" + $0.id.rawValue.uuidString })
    }

    /// Lead workers whose parent lead runs on this Mac (`#214`): `placement: auto` keeps them in the Mac
    /// git directory unless remote overflow is required. Thread-safe mirror for off-MainActor launch paths.
    private nonisolated static let macLeadStore = MacLeadPlacementStore()

    nonisolated static func noteMacLeadPlacement(
        delegation: String, directory: String?, inMainCheckout: Bool,
    ) {
        macLeadStore.note(delegation: delegation, directory: directory, inMainCheckout: inMainCheckout)
    }

    nonisolated static func releaseMacLeadDelegation(_ delegation: String) {
        macLeadStore.release(delegation)
    }

    nonisolated static func isMacLeadDirectory(_ directory: String) -> Bool {
        macLeadStore.isMacLeadDirectory(directory)
    }

    nonisolated static func isPlacedInMainCheckout(_ directory: String) -> Bool {
        macLeadStore.isPlacedInMainCheckout(directory)
    }
}

private final class MacLeadPlacementStore: @unchecked Sendable {
    private let lock = NSLock()
    private var directories: Set<String> = []
    private var delegations: Set<String> = []
    private var mainCheckouts: Set<String> = []

    func note(delegation: String, directory: String?, inMainCheckout: Bool) {
        lock.withLock {
            delegations.insert(delegation)
            if let directory {
                let standardized = URL(fileURLWithPath: directory).standardizedFileURL.path
                directories.insert(standardized)
                if inMainCheckout {
                    mainCheckouts.insert(standardized)
                }
            }
        }
    }

    func release(_ delegation: String) {
        lock.withLock { _ = delegations.remove(delegation) }
    }

    func isMacLeadDirectory(_ directory: String) -> Bool {
        let standardized = URL(fileURLWithPath: directory).standardizedFileURL.path
        let folder = URL(fileURLWithPath: standardized).lastPathComponent
        return lock.withLock {
            directories.contains(standardized) || delegations.contains { folder.hasSuffix("-" + $0) }
        }
    }

    func isPlacedInMainCheckout(_ directory: String) -> Bool {
        let standardized = URL(fileURLWithPath: directory).standardizedFileURL.path
        return lock.withLock { mainCheckouts.contains(standardized) }
    }
}

extension CockpitRootView {
    nonisolated static func mainCheckoutFacts(
        _ root: URL, base: GitMainCheckoutBase, executor: any GitCommandExecuting,
    ) async -> WorkerPlacement.MainCheckout? {
        guard let checkout = try? await GitWorkspaceService(executor: executor).inspect(root),
              checkout.directory.standardizedFileURL == root,
              let files = try? GitWorkspaceParsing.statusPaths(checkout.status) else { return nil }
        return .init(
            directory: root.path, branch: checkout.branch, uncommitted: files, defaultBranch: base.defaultBranch,
            levelWithOrigin: base.levelWithOrigin,
        )
    }

    /// The first process of this user whose working directory lies in `folder`, named for the log.
    nonisolated static func processHolding(_ folder: String) -> String? {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return "unlesbarer Prozessliste" }
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 64)
        let count = pids.withUnsafeMutableBufferPointer {
            proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.size))
        }
        guard count > 0 else { return "unlesbarer Prozessliste" }
        for pid in pids.prefix(Int(count)) where pid > 0 && pid != getpid() {
            guard let directory = SessionDirectoryRepair.processDirectory(pid), isInside(directory, folder)
            else { continue }
            var name = [UInt8](repeating: 0, count: 256)
            let length = proc_name(pid, &name, UInt32(name.count))
            return "Prozess \(pid) (\(String(bytes: name.prefix(Int(max(length, 0))), encoding: .utf8) ?? "?"))"
        }
        return nil
    }
}
