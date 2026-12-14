import CoreDomain
import Foundation
import InstructionFeature

@MainActor
enum CockpitRoleChangeRun {
    static var lastPass = Date.distantPast
    /// Modification dates of the last pass: an unchanged file is not read again.
    static var stamps: [String: Date] = [:]
    static var passes = 0
}

extension CockpitRootView {
    /// Once a minute: changed role files and project rules reach the running sessions they concern. The
    /// first pass of a run only records: every session of this run read the files at its own start.
    func announceRoleChanges(now: Date = Date()) async {
        guard isPrimaryWindow, didBootstrapWorkspace,
              now.timeIntervalSince(CockpitRoleChangeRun.lastPass) >= CockpitRoleChangeNotes.interval else { return }
        CockpitRoleChangeRun.lastPass = now
        let watches = CockpitRoleChangeNotes.watches(projects: projectController.projects.map {
            ($0.id, $0.name, $0.canonicalPath)
        })
        let stamps = CockpitRoleChangeRun.stamps
        let silent = CockpitRoleChangeRun.passes == 0
        let pass = await Task.detached(priority: .utility) {
            Self.roleChangePass(watches, stamps: stamps, silent: silent)
        }.value
        CockpitRoleChangeRun.passes += 1
        CockpitRoleChangeRun.stamps = pass.stamps
        if !silent {
            deliverRoleChanges(pass.changes)
        }
        guard pass.changed else { return }
        let seen = pass.seen
        await Task.detached(priority: .utility) { CockpitRoleChangeNotes.save(seen) }.value
    }

    nonisolated static func roleChangePass(
        _ watches: [CockpitRoleChangeNotes.Watch], stamps: [String: Date], silent: Bool,
    ) -> CockpitRoleChangeNotes.Pass {
        var next: [String: Date] = [:]
        for watch in watches {
            let values = try? URL(fileURLWithPath: watch.path).resourceValues(forKeys: [.contentModificationDateKey])
            next[watch.path] = values?.contentModificationDate ?? .distantPast
        }
        let seen = CockpitRoleChangeNotes.load() ?? [:]
        // A file missing at the last pass is read again: only a second miss counts as its removal.
        let touched = watches.filter {
            stamps[$0.path] == nil || stamps[$0.path] != next[$0.path] || seen[$0.path]?.missing == true
        }
        let result = CockpitRoleChangeNotes.changes(
            touched, seen: seen, silent: silent, read: CockpitRoleChangeNotes.readFile,
        )
        return .init(changes: result.changes, seen: result.seen, stamps: next, changed: result.seen != seen)
    }

    /// One note per session and pass, however many of its files changed.
    func deliverRoleChanges(_ changes: [CockpitRoleChangeNotes.Change]) {
        guard !changes.isEmpty else { return }
        var notes: [SessionID: [String]] = [:]
        for change in changes {
            let recipients = roleChangeRecipients(change.watch)
            for session in recipients {
                notes[session, default: []].append(CockpitRoleChangeNotes.note(change))
            }
            let line = "role-change \(change.watch.name) \(change.digest.prefix(12)) → \(recipients.count) sessions"
            CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        }
        for (session, texts) in notes {
            CockpitWorkerLinks.shared.queue(texts.joined(separator: "\n\n"), for: session, sender: .cockpit)
        }
    }

    /// Running sessions of the watched role (lead or worker) or, for a project's `AGENTS.md`, of the project.
    func roleChangeRecipients(_ watch: CockpitRoleChangeNotes.Watch) -> [SessionID] {
        workspaceSessions.compactMap { session in
            guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
                  watch.projectID.map({ $0 == session.projectID }) ?? true,
                  watch.role.map({ $0 == cockpitRole(of: session.id) }) ?? true else { return nil }
            return session.id
        }
    }

    /// The role file a session was started with: a bound lead, a delegated worker, else none.
    func cockpitRole(of id: SessionID) -> CockpitRole? {
        if isProjectLeadTile(id) {
            return .lead
        }
        let worker = isWorkerTile(id) || workerTaskClass(id) != nil
            || CockpitSessionRoles.shared.role(for: id)?.name == "Worker"
        return worker ? .worker : nil
    }
}
