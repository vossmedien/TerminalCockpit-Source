import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import ReleaseChannelFeature

/// Sessions of one repository that meet in the same checkout or the same files. Found from Git
/// alone, for any provider; the sessions hear about each new overlap once (see `ParallelWorkLedger`).
@MainActor
enum CockpitParallelWork {
    static let interval: TimeInterval = 3 * 60
    static var lastRun = Date.distantPast
    static var ledger = ParallelWorkLedger(defaults: .cockpit)
    /// Each running checkout is read again only after it or its Git directory changed; a pass without
    /// changes starts no Git (build 1898: about 34 Git processes per running session every pass).
    static let checkouts = GitCheckoutChangesCache(clock: CockpitGitWorkspace.changes)
    /// Per pair of sessions: the files already named and when they last heard about each other.
    static var reported: [String: ParallelWorkLedger.Entry] {
        ledger.entries
    }

    /// The current overlaps as lines for the coordinator's picture of the Cockpit.
    static var summary: [String] = []
    /// The current overlaps as pairs, for the canvas's warning edges.
    static var overlaps: [CanvasOverlap] = []

    /// One session with the changes of its own checkout.
    struct Checkout {
        let session: WorkspaceSession
        let changes: CheckoutChanges
    }

    /// One text for one session.
    struct Notice: Equatable {
        let session: SessionID
        let text: String
    }

    /// The only checkouts a pass reads: running sessions of projects where at least two run.
    static func groups(_ sessions: [WorkspaceSession], running: (SessionID) -> Bool) -> [[WorkspaceSession]] {
        Dictionary(grouping: sessions.filter { running($0.id) }, by: \.projectID).values.filter { $0.count > 1 }
    }

    /// Pairs whose own changes meet. What a session committed since its branch point and what it has
    /// not committed yet are its own work; a probe that changed nothing has nothing to report and never
    /// pairs (#109: such probes were named the distance of their worktree to main).
    /// A lead and the worker it placed in its own checkout share it by the placement's decision, told in the brief
    /// with path-limited commits (#104); that is no parallel work (#194: both heard „im selben Arbeitsbaum“).
    static func pairs(
        _ checkouts: [Checkout], parent: (SessionID) -> SessionID? = { _ in nil },
    ) -> [(first: Checkout, second: Checkout, overlap: ParallelWorkOverlap)] {
        let working = checkouts.filter { !$0.changes.files.isEmpty }
        var pairs: [(first: Checkout, second: Checkout, overlap: ParallelWorkOverlap)] = []
        for (index, first) in working.enumerated() {
            for second in working[(index + 1)...] {
                guard let overlap = GitParallelWork.overlaps([first.changes, second.changes]).first else {
                    continue
                }
                let (one, two) = (first.session.id, second.session.id)
                if overlap.sharesCheckout, parent(one) == two || parent(two) == one {
                    continue
                }
                pairs.append((first, second, overlap))
            }
        }
        return pairs
    }

    /// Both sessions of a pair hear about it, each about the other's branch and files.
    static func notices(
        for overlap: ParallelWorkOverlap, first: WorkspaceSession, second: WorkspaceSession,
    ) -> [Notice] {
        [
            Notice(
                session: first.id,
                text: notice(other: second.session, branch: overlap.second.branch, overlap: overlap),
            ),
            Notice(
                session: second.id,
                text: notice(other: first.session, branch: overlap.first.branch, overlap: overlap),
            ),
        ]
    }

    /// A queued notice is only worth typing while its session still takes one: a worker that reports
    /// or a tile that finishes before the queue reached it must not get a new turn for it (27.10.2026).
    static let noticeMarker = "[Cockpit] Parallelarbeit: "

    static func isNotice(_ text: String) -> Bool {
        text.hasPrefix(noticeMarker)
    }

    /// The way the ordinary queue hands a text to that tile; it names the tile, not a guessed channel.
    static func channel(_ session: WorkspaceSession?) -> String {
        guard let session else { return "typed" }
        if session.isOpenCodeSession {
            return "opencode"
        }
        return session.isClaudeSession ? "claude" : "codex"
    }

    /// Every checkout's changes, read `gitReaders` at a time. In build 1916 (TC#92) the reads ran
    /// one session after another; a cache miss each returned to a starved main actor, and ~40 sessions
    /// held the housekeeping slot for minutes. A cached checkout still answers without any Git.
    static let gitReaders = 4

    static func changes(
        of directories: [String], read: @escaping @MainActor (String) async -> CheckoutChanges?,
    ) async -> [String: CheckoutChanges] {
        let ordered = Set(directories).sorted()
        var found: [String: CheckoutChanges] = [:]
        for start in stride(from: 0, to: ordered.count, by: gitReaders) {
            let reads = ordered[start ..< min(start + gitReaders, ordered.count)].map { directory in
                (directory, Task { @MainActor in await read(directory) })
            }
            for (directory, task) in reads {
                found[directory] = await task.value
            }
        }
        return found
    }

    static func key(_ first: SessionID, _ second: SessionID) -> String {
        [first, second].map(\.rawValue.uuidString).sorted().joined(separator: "|")
    }

    /// A resting finished session hears nothing: a reported worker or a done tile has no further edits
    /// to coordinate, and the notice started a new turn there that read as input after its report and
    /// held the tile open for good (27.10.2026: most of 34 done worker tiles had such a later turn). A
    /// reopened worker that works again keeps hearing about overlaps.
    static func takesNotice(reported: Bool, status: SessionStatus?) -> Bool {
        status?.isBusy == true || (!reported && status != .done)
    }

    static func notice(other: String, branch: String, overlap: ParallelWorkOverlap) -> String {
        if overlap.sharesCheckout {
            return "[Cockpit] Parallelarbeit: „\(other)“ arbeitet im selben Arbeitsbaum wie du. Ändert nur "
                + "Dateien eures eigenen Auftrags, committet sie einzeln und nie mit `git add -A`, und stimmt "
                + "Builds, Server und Deploys nicht gleichzeitig an."
        }
        let files = overlap.files.prefix(12).joined(separator: ", ")
        return "[Cockpit] Parallelarbeit: „\(other)“ (Branch \(branch)) ändert dieselben Dateien: \(files). "
            + "Ändere sie nur, wenn dein Auftrag es verlangt, halte die Änderungen dort klein und nenne sie "
            + "in deinem Bericht, damit das Zusammenführen gelingt."
    }
}

extension CockpitRootView {
    func watchParallelWork() async {
        guard Date().timeIntervalSince(CockpitParallelWork.lastRun) >= CockpitParallelWork.interval else { return }
        CockpitParallelWork.lastRun = Date()
        let groups = CockpitParallelWork.groups(workspaceSessions) {
            runtimeStore.runtime(for: $0)?.lifecycle.isRunning == true
        }
        let directories = groups.flatMap { $0.map(\.path) }
        CockpitParallelWork.checkouts.retain(Set(directories))
        CockpitGitWorkspace.watch(directories, for: "parallel-work")
        var lines: [String] = []
        var pairs: [CanvasOverlap] = []
        dropFinishedNotices()
        let changes = await CockpitParallelWork.changes(of: directories) { directory in
            await CockpitParallelWork.checkouts.changes(in: directory, executor: CockpitGitWorkspace.executor)
        }
        for sessions in groups {
            let checkouts = sessions.compactMap { session in
                changes[session.path].map { CockpitParallelWork.Checkout(session: session, changes: $0) }
            }
            for pair in CockpitParallelWork.pairs(checkouts, parent: { CockpitWorkerLinks.shared.links[$0]?.parent }) {
                lines.append(describe(pair.first.session, pair.second.session, pair.overlap))
                pairs.append(CanvasOverlap(
                    first: pair.first.session.id, second: pair.second.session.id, files: pair.overlap.files,
                    sharesCheckout: pair.overlap.sharesCheckout,
                ))
                report(pair.overlap, pair.first.session, pair.second.session)
            }
        }
        CockpitParallelWork.summary = lines
        CockpitParallelWork.overlaps = pairs
    }

    private func describe(_ first: WorkspaceSession, _ second: WorkspaceSession, _ overlap: ParallelWorkOverlap)
        -> String {
        let what = overlap.sharesCheckout ? "gleicher Arbeitsbaum" : overlap.files.prefix(8).joined(separator: ", ")
        return "- \(first.project) · \(first.session) und \(second.session): \(what)"
    }

    /// Notices still waiting in the queue leave it when their session no longer takes one: the queue
    /// types when a tile is ready, not while it still works, so a worker that reported in between
    /// would get a new turn for a notice that no longer concerns it (27.10.2026).
    private func dropFinishedNotices() {
        let links = CockpitWorkerLinks.shared
        for (session, entries) in links.queuedInputs {
            let notices = entries.map(\.text).filter(CockpitParallelWork.isNotice)
            guard !notices.isEmpty else { continue }
            let tile = workspaceSessions.first { $0.id == session }
            let takes = tile.map {
                CockpitParallelWork.takesNotice(
                    reported: links.links[session]?.reported == true, status: sessionStatus(for: $0),
                )
            } ?? false
            guard !takes else { continue }
            for text in notices {
                links.removeInput(text, for: session)
            }
        }
    }

    private func report(_ overlap: ParallelWorkOverlap, _ first: WorkspaceSession, _ second: WorkspaceSession) {
        let key = CockpitParallelWork.key(first.id, second.id)
        guard CockpitParallelWork.ledger.admits(overlap, key: key) else { return }
        CockpitParallelWork.ledger.record(overlap, key: key)
        CockpitOrchestrationLog.logger.notice("parallel work overlap in \(first.project, privacy: .public)")
        // Over the ordinary queue: it hands a text to a tile only when the tile is ready for it
        // (`takesQueuedInput`) and takes a Claude tile's own channel first. Sent straight, the notice
        // typed regardless of a waiting input and pressed Return into an OpenCode form (#109, F-B).
        let links = CockpitWorkerLinks.shared
        let notices = CockpitParallelWork.notices(for: overlap, first: first, second: second).filter { notice in
            CockpitParallelWork.takesNotice(
                reported: links.links[notice.session]?.reported == true,
                status: workspaceSessions.first { $0.id == notice.session }.map(sessionStatus(for:)),
            )
        }
        guard !notices.isEmpty else { return }
        for notice in notices {
            let session = workspaceSessions.first { $0.id == notice.session }
            links.queue(notice.text, for: notice.session, sender: .cockpit)
            let line = "parallel work notice to \(notice.session.rawValue.uuidString) via queue "
                + "(\(CockpitParallelWork.channel(session)))"
            CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        }
    }
}
