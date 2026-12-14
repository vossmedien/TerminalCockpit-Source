import Foundation
import Synchronization

/// What the way back kept aside instead of bringing it into the worker's branch here: the worker
/// switched its remote worktree to `head`, or rewrote its branch so that `divergedTip` does not
/// continue this Mac's branch. The commits are on this Mac under `savedReference`.
public struct RemoteReturnNotice: Equatable, Sendable {
    public let tileID: UUID
    public let site: String
    public let branch: String
    public let head: String?
    public let divergedTip: String?

    public init(tileID: UUID, site: String, branch: String, head: String?, divergedTip: String?) {
        self.tileID = tileID
        self.site = site
        self.branch = branch
        self.head = head
        self.divergedTip = divergedTip
    }

    public func savedReference(_ branch: String) -> String {
        RemoteWorkspaceSync.savedReference(site: site, branch: branch)
    }
}

/// Who hears of a `RemoteReturnNotice`. The app sets it once and tells the worker's lead; the log
/// alone reached nobody, and three workers' commits stayed in the site's repository unseen.
public enum RemoteReturnNotices {
    private static let receiver = Mutex<(@Sendable (RemoteReturnNotice) -> Void)?>(nil)

    public static func deliver(to receiver: @escaping @Sendable (RemoteReturnNotice) -> Void) {
        self.receiver.withLock { $0 = receiver }
    }

    static func post(_ notice: RemoteReturnNotice) {
        receiver.withLock { $0 }?(notice)
    }
}

/// Keeps recorded sessions in step: every 20 seconds their commits, a snapshot of uncommitted work and
/// their transcripts come here and the tunnel is rebuilt when it fell; a relayed hook or a commit
/// triggers the same sooner. Transcripts come first and on their own queue: behind every recorded
/// tile's commits a dialog's question and answer reached the app minutes late (TC#256). When
/// this Mac's worktree is gone (the result was integrated and cleaned up), the remote worktree,
/// the relay registration and the record end too.
extension RemoteSessionService {
    /// Transcript pulls, apart from `maintenance` and per site, so a site that hangs holds no other's;
    /// at most one waits per tile.
    private static let mirrorQueues = Mutex<[String: DispatchQueue]>([:])
    private static let pendingMirrors = Mutex<Set<UUID>>([])

    private var mirrors: DispatchQueue {
        let name = site.name
        return Self.mirrorQueues.withLock { queues in
            if let queue = queues[name] {
                return queue
            }
            let queue = DispatchQueue(label: "de.exampleorg.TerminalCockpit.remote-mirrors.\(name)", qos: .utility)
            queues[name] = queue
            return queue
        }
    }

    func startMaintenance() {
        maintenance.async { [self] in
            guard !maintenanceRunning else { return }
            maintenanceRunning = true
            let timer = DispatchSource.makeTimerSource(queue: maintenance)
            timer.schedule(deadline: .now() + 20, repeating: 20, leeway: .seconds(5))
            timer.setEventHandler { [weak self] in self?.maintainAll() }
            timer.resume()
            maintenanceTimer = timer
        }
    }

    func maintainAll() {
        let records = registry.all().filter { $0.site == site.name }
        guard !records.isEmpty else { return }
        let name = site.name
        do {
            try link.ensure()
        } catch {
            Self.logger.error("\(name, privacy: .public) unreachable: \(String(describing: error), privacy: .public)")
            return
        }
        for record in records where FileManager.default.fileExists(atPath: record.workspace.directory) {
            mirror(record.tileID)
        }
        for record in records {
            guard FileManager.default.fileExists(atPath: record.workspace.directory) else {
                // A process still running there keeps its worktree, and so does work not yet here.
                if (try? RemoteHostProbe(site: site).isRunning(key: record.key)) == false,
                   (try? RemoteWorkspaceSync(site: site).isSettled(record.workspace, head: record.returned?.head))
                   == true {
                    retire(record)
                }
                continue
            }
            pull(record.tileID)
            do {
                try RemoteWorkspaceSync(site: site).snapshot(record.workspace)
            } catch {
                Self.logger
                    .error("snapshot \(record.key, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
    }

    func pull(_ tileID: UUID) {
        guard var record = registry.record(for: tileID) else { return }
        let sync = RemoteWorkspaceSync(site: site)
        var state = record.returned ?? .init()
        do {
            // The other branch first: its notice does not wait for a recorded branch that cannot come.
            state.head = try sync.keepOther(record.workspace, seen: state.head) ?? state.head
            try note(state, for: &record)
            state.divergedTip = try sync.pull(record.workspace)
            try note(state, for: &record)
        } catch {
            Self.logger.error("pull \(record.key, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    /// Records what the way back saw and posts a notice once per change: a new other branch, or a new
    /// tip that does not continue the branch here. The other branch stays recorded when the worker
    /// returns or its worktree is gone, because the clean-up asks for it then.
    func note(_ state: RemoteWorkspaceSync.Returned, for record: inout RemoteSessionRecord) throws {
        let known = record.returned ?? .init()
        guard state != known else { return }
        record.returned = state
        try registry.save(record)
        let head = state.head != known.head ? state.head : nil
        let tip = state.divergedTip != known.divergedTip ? state.divergedTip : nil
        guard head != nil || tip != nil else { return }
        let (key, name) = (record.key, site.name)
        Self.logger.notice("return of \(key, privacy: .public) on \(name, privacy: .public) kept aside")
        RemoteReturnNotices.post(.init(
            tileID: record.tileID, site: name, branch: record.workspace.branch, head: head, divergedTip: tip,
        ))
    }

    /// Mirrors after a relayed command, at most once per half second per tile.
    func scheduleMirror(_ tileID: UUID) {
        mirror(tileID, after: 0.5)
    }

    /// One pull of the tile's transcript on its site's queue, for a caller that must not wait on `ssh`.
    public func queueMirror(_ tileID: UUID) {
        mirror(tileID)
    }

    /// Queues one pull of the tile's transcript unless one already waits; it reads the record when it runs.
    private func mirror(_ tileID: UUID, after delay: TimeInterval = 0) {
        guard Self.pendingMirrors.withLock({ $0.insert(tileID).inserted }) else { return }
        mirrors.asyncAfter(deadline: .now() + delay) { [self] in
            Self.pendingMirrors.withLock { _ = $0.remove(tileID) }
            refreshMirror(tileID)
        }
    }

    private func retire(_ record: RemoteSessionRecord) {
        callbacks.unregister(token: record.token)
        try? RemoteWorkspaceSync(site: site).remove(record.workspace)
        registry.remove(record.tileID)
        let name = site.name
        Self.logger.notice("retired \(record.key, privacy: .public) on \(name, privacy: .public)")
    }
}
