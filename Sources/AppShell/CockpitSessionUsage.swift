import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import Observation
import ProjectFeature
import UsageFeature

/// Token use per session, read from the CLIs' own records, for the dashboard and worker costs.
@MainActor
@Observable
final class CockpitSessionUsage {
    static let shared = CockpitSessionUsage()

    private(set) var reports: [SessionID: SessionTokenReport] = [:]

    func record(_ report: SessionTokenReport?, for session: SessionID) {
        guard let report, reports[session] != report else { return }
        reports[session] = report
    }

    /// One assignment per read pass: an in-place subscript write notifies observers even when the
    /// value is unchanged, so 26 unchanged reports re-rendered their readers 26 times.
    func record(_ read: [SessionID: SessionTokenReport]) {
        let merged = reports.merging(read) { _, new in new }
        guard merged != reports else { return }
        reports = merged
    }
}

/// Where a session's token use is read; resolved on the main actor, read off it.
enum SessionUsageSource: Sendable {
    case claude(transcript: URL)
    case codex(threadID: String, codexHome: URL)

    func read() async -> SessionTokenReport? {
        switch self {
        case let .claude(transcript): await SessionTokenLedger.shared.claude(transcript: transcript)
        case let .codex(threadID, home): await SessionTokenLedger.shared.codex(threadID: threadID, codexHome: home)
        }
    }
}

extension CockpitRootView {
    /// Reads every running session's token use; Claude transcripts are read incrementally.
    func refreshSessionUsage() async {
        let running = workspaceSessions.filter { runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true }
        // All reads in one hop off the main actor and one back: per-session hops each waited for the
        // main thread and kept this slot busy for up to 305 s under load (build 1614).
        let sources = running.compactMap { session in usageSource(of: session).map { (session.id, $0) } }
        CockpitLoopSlotWatchdog.step("readUsage \(sources.count) sessions")
        let reports = await Task.detached(priority: .utility) {
            var reports: [SessionID: SessionTokenReport] = [:]
            for (id, source) in sources {
                reports[id] = await source.read()
            }
            return reports
        }.value
        CockpitSessionUsage.shared.record(reports)
        CockpitOrchestrationLog.logger.notice("session usage read for \(reports.count) of \(running.count) sessions")
        CockpitLoopSlotWatchdog.step("noticeAcceptedWorkers")
        await noticeAcceptedWorkers()
    }

    func readUsage(of session: WorkspaceSession) async -> SessionTokenReport? {
        await usageSource(of: session)?.read()
    }

    func usageSource(of session: WorkspaceSession) -> SessionUsageSource? {
        guard let threadID = session.threadID else { return nil }
        if session.isClaudeSession {
            guard let conversation = UUID(uuidString: threadID) else { return nil }
            return .claude(transcript: ClaudeTranscriptStore.transcriptURL(
                sessionID: conversation, workingDirectory: URL(fileURLWithPath: session.path),
                configurationDirectory: ClaudeAccountsController.shared.configurationDirectory(for: session.accountID),
            ))
        }
        guard let home = codexHome(of: session) else { return nil }
        return .codex(threadID: threadID, codexHome: home)
    }

    func codexHome(of session: WorkspaceSession) -> URL? {
        accountController.accounts.first(where: { $0.id == session.accountID })?.location.codexHome
    }

    /// The worker's own token use and model when it reports; kept with its link, so the cost of
    /// each accepted change can be shown later, and on its delegation receipt for the D5 measurement.
    func workerCostLine(_ worker: SessionID, link: WorkerLink) async -> String? {
        guard let session = workspaceSessions.first(where: { $0.id == worker }) else { return nil }
        let report = await readUsage(of: session)
        if let report {
            CockpitSessionUsage.shared.record(report, for: worker)
            CockpitWorkerLinks.shared.setCost(report.usage, model: report.model, for: worker)
        }
        let receipt = await recordDelegationCost(report, session: session, link: link)
        guard let report else { return nil }
        return DelegationCostLine.render(
            usage: report.usage, model: report.model, turns: receipt?.cost?.turns,
            wallSeconds: receipt?.cost?.wallSeconds, jev: receipt?.jevRecommendation,
        )
    }

    /// A successful worker's branch that reached the project's main line counts as accepted; so does a
    /// clean, integrated (or change-free) branch once its report settled (`CockpitWorkerRetirement`).
    private func noticeAcceptedWorkers() async {
        var fingerprints: [String: String?] = [:]
        for (worker, link, checkout) in watchUnacceptedWorkers() {
            guard let branch = link.branch,
                  let project = link.projectID.flatMap({ id in projectController.projects.first { $0.id == id } })
            else { continue }
            // Without its tile only refs decide; unchanged refs skip Git (1691: ~10 git spawns/s for 116 links).
            let tileless = !workspaceSessions.contains { $0.id == worker }
            let refs = tileless ? await refsFingerprint(project.canonicalPath, cache: &fingerprints) : nil
            if let refs, CockpitWorkerRetention.mergeChecks[link.delegationID] == refs {
                continue
            }
            // Unchanged worktree and repository: the last "not merged" (or unanswerable) still holds. Build
            // 1898 asked Git about 49 such branches every 30 s; 48 of them no longer existed.
            let stamp = CockpitGitWorkspace.stamp(of: checkout), now = Date()
            let known = CockpitWorkerRetention.unmergedBranches.answer(for: link.delegationID, stamp: stamp, now: now)
            if known != nil, tileless {
                continue
            }
            let merged = known != nil ? false : await GitParallelWork.isMerged(
                branch: branch, into: URL(fileURLWithPath: project.canonicalPath),
                executor: CockpitGitWorkspace.executor,
            )
            if known == nil, merged != true {
                CockpitWorkerRetention.unmergedBranches.record(true, for: link.delegationID, stamp: stamp, at: now)
            }
            var accepted = merged == true
            if !accepted {
                accepted = await workerAcceptanceByIntegration(worker, link: link, project: project)
            }
            // Only Git's definite "not merged" is remembered; an unanswered check runs again next pass.
            CockpitWorkerRetention.mergeChecks[link.delegationID] = merged == false && !accepted ? refs : nil
            if accepted {
                CockpitWorkerLinks.shared.markAccepted(worker)
                let (inbox, id) = (DelegationInbox.standard, link.delegationID)
                _ = await Task.detached(priority: .utility) { inbox.noteSessionMerged(id: id) }.value
            }
        }
    }

    /// Successful, unaccepted worker links with the checkout whose changes renew their Git answers.
    private func watchUnacceptedWorkers() -> [(SessionID, WorkerLink, String)] {
        let pending = CockpitWorkerLinks.shared.links.compactMap { worker, link -> (SessionID, WorkerLink, String)? in
            guard link.outcome == .success, link.accepted != true, link.branch != nil,
                  let project = link.projectID.flatMap({ id in projectController.projects.first { $0.id == id } })
            else { return nil }
            return (worker, link, link.worktree ?? project.canonicalPath)
        }
        CockpitGitWorkspace.watch(pending.map(\.2), for: "accepted-workers")
        let ids = Set(pending.map(\.1.delegationID))
        CockpitWorkerRetention.unmergedBranches.retain(ids)
        CockpitWorkerRetention.workerGitStates.retain(ids)
        return pending
    }

    /// One stat walk per repository and pass, off the main thread.
    private func refsFingerprint(_ path: String, cache: inout [String: String?]) async -> String? {
        if let known = cache[path] {
            return known
        }
        let fingerprint = await Task.detached(priority: .utility) {
            GitRefsFingerprint.of(repository: URL(fileURLWithPath: path))
        }.value
        cache[path] = fingerprint
        return fingerprint
    }
}
