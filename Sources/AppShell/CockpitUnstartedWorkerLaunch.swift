import CockpitInboxFeature
import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// Proof that a planned worker start never reached its first possible process effect.
/// Anything else, including a missing watch, stays "may have started": unknown, never replayed.
@MainActor
enum CockpitWorkerStartAttempts {
    /// One entry per worker start in flight; each start ends its own watch.
    private static var watched: [SessionID: Bool] = [:]
    /// The delegation whose receipt a watched start updates while the host queues it.
    private static var delegations: [SessionID: String] = [:]

    static func watch(_ id: SessionID, delegation: String? = nil) {
        watched[id] = false
        delegations[id] = delegation
    }

    /// Called immediately before the first effect that may start a process for this tile.
    static func mayStart(_ id: SessionID) {
        if watched[id] != nil {
            watched[id] = true
        }
    }

    static func reachedStart(_ id: SessionID) -> Bool {
        watched[id] == true
    }

    /// The host answered that attempt with a queued ticket: it spawned nothing. Only the caller that
    /// saw no earlier process effect (`reachedStart` false before its attempt) may call this.
    static func returnBeforeStart(_ id: SessionID) {
        if watched[id] == true {
            watched[id] = false
        }
    }

    /// Ends the watch; true only when it was watched and never reached that boundary.
    static func endWatch(_ id: SessionID) -> Bool {
        delegations[id] = nil
        return watched.removeValue(forKey: id) == false
    }

    /// While the host queues the start, its approved receipt says so (`hostWait`); nil clears it.
    static func noteHostWait(_ id: SessionID, reason: String?, inbox: DelegationInbox = .standard) {
        guard let delegation = delegations[id] else { return }
        let text = reason.map { reason in
            String(
                localized: """
                Wartet auf Host-Ressourcen (\(reason)); eingereiht, noch nichts gestartet. \
                Nicht neu senden: der Start folgt automatisch.
                """,
                bundle: .main,
            )
        }
        guard var receipt = inbox.externalReceipt(id: delegation), receipt.state == .approved,
              receipt.hostWait != text else { return }
        receipt.hostWait = text
        receipt.updatedAt = Date()
        try? inbox.save(receipt)
    }

    /// Ends exactly this still-launching receipt as failed, which releases its owned-files claim.
    static func failUnstartedLaunch(
        _ intentID: String, reason: String, journal: NativeInstructionJournal,
    ) async -> Bool {
        guard let current = try? await journal.lookup(intentID)?.receipt, current.launchPlan != nil,
              current.launchState == .launching, current.phase == .waiting else { return false }
        let detail = "Kein Workerprozess gestartet: " + String(reason.prefix(1500))
        return await (try? journal.transition(intentID, to: .failed, detail: detail, expectedReceipt: current)) != nil
    }
}

extension CockpitRootView {
    /// The one end of a failed planned worker launch: definite only with proof that no process
    /// started; then its untouched worktree goes too. Otherwise unknown, as before.
    func settleFailedWorkerLaunch(
        _ receipt: NativeInstructionReceipt, project: PersistedProject, error: any Error,
    ) async throws {
        guard CockpitWorkerStartAttempts.endWatch(receipt.target.sessionID),
              await CockpitWorkerStartAttempts.failUnstartedLaunch(
                  receipt.intentID, reason: error.localizedDescription, journal: .shared,
              ) else {
            try await NativeInstructionJournal.shared.markLaunchUnknown(receipt.intentID)
            return
        }
        CockpitOrchestrationLog.logger.notice(
            "worker launch \(receipt.intentID, privacy: .public) failed before its process; claim released",
        )
        CockpitWorkerPlacements.release(String(receipt.intentID.dropFirst("worker-handoff:".count)))
        if let plan = receipt.launchPlan, let branch = plan.branch {
            await removeUntouchedWorkerWorktree(
                plan.workingDirectory, branch: branch, repository: project.canonicalPath,
            )
        }
    }

    /// No journal claim means no launch began; a launch that failed before its process is definite too.
    static func externalStartEnd(
        _ delegation: String, journal: NativeInstructionJournal,
    ) async -> ExternalDelegationReceipt.State {
        do {
            guard let receipt = try await journal.lookup("worker-handoff:" + delegation)?.receipt else {
                return .declined
            }
            return receipt.phase == .failed && [.planned, .launching].contains(receipt.launchState)
                ? .declined : .unknown
        } catch {
            return .unknown
        }
    }

    /// Before its journal claim no launch can exist, so a failed claim leaves no worktree behind,
    /// unless a stored record (another attempt's claim) or an unreadable journal says otherwise.
    func releasingUnclaimedWorktree<Value>(
        _ place: (directory: String, branch: String?), intentID: String, project: PersistedProject,
        _ claim: () async throws -> Value,
    ) async throws -> Value {
        do {
            return try await claim()
        } catch {
            // A taken-over worktree is the predecessor's: its successor's failed start never removes it.
            let delegation = String(intentID.dropFirst("worker-handoff:".count))
            let tookOver = CockpitWorkerPlacements.tookOver(delegation)
            let unclaimed = await (try? NativeInstructionJournal.shared.lookup(intentID) == nil) == true
            // No claim, no worker: its parallel-writer place goes; another attempt's claim keeps it held.
            if tookOver || unclaimed {
                CockpitWorkerPlacements.release(delegation)
            }
            if let branch = place.branch, !tookOver, unclaimed {
                await removeUntouchedWorkerWorktree(place.directory, branch: branch, repository: project.canonicalPath)
            }
            throw error
        }
    }

    func removeUntouchedWorkerWorktree(_ directory: String, branch: String, repository: String) async {
        // A follow-up's start plan names its predecessor's worktree (#104); that one is never this cleanup's.
        let path = URL(fileURLWithPath: directory).standardizedFileURL.path
        guard !CockpitWorkerLinks.shared.links.values.contains(where: {
            $0.reported && $0.worktree.map { URL(fileURLWithPath: $0).standardizedFileURL.path } == path
        }) else {
            return CockpitOrchestrationLog.logger.notice(
                "unstarted worker worktree \(directory) kept: worktree of a reported predecessor",
            )
        }
        let outcome = await GitWorktrees.removeIfUntouched(
            directory: URL(fileURLWithPath: directory), branch: branch,
            repository: URL(fileURLWithPath: repository), executor: CockpitGitWorkspace.executor,
        )
        if case let .kept(reason) = outcome {
            CockpitOrchestrationLog.logger.notice(
                "unstarted worker worktree \(directory) kept: \(reason, privacy: .public)",
            )
        } else {
            CockpitOrchestrationLog.logger.notice("unstarted worker worktree \(directory) removed")
        }
    }
}
