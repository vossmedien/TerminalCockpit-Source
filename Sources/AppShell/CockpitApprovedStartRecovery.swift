import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature
import TerminalSwiftTermAdapter

/// What an approved delegation's start needs, kept from before its receipt says `approved`.
struct CockpitApprovedStart: Codable, Equatable, Sendable {
    var action: OrchestratorAction
    /// An external agent's request, or the session delegation awaiting its worker.
    var request: DelegationRequest?
    var pending: PendingDelegation?
    /// The Claude API account the requester named, which only this start may use.
    var explicitAccount: AccountID?
    var resumes = 0
    /// Approved on the iPhone: that approval held for one attempt and is never replayed without it.
    var requiresDevice = false
}

/// An `approved` receipt no start of this run owns: decided from the journal, which alone says whether
/// a process may exist, so a start is run again only while it provably has not begun, and a stored
/// plan or a reserved tile is taken up rather than started twice (`beginPlannedLaunch`).
@MainActor
enum CockpitApprovedStarts {
    /// Starts of this run; another owner's receipt is never touched.
    static var inFlight = Set<String>()
    /// A failed start's decline and a finished start's `started` are written just after its task ends.
    nonisolated static let settleGrace: TimeInterval = 60
    /// Each restart may resume a start; only a start that keeps being cut off runs out.
    nonisolated static let resumeLimit = 3

    enum Resolution: Equatable {
        /// Nothing of the start exists, or its tile does: run it, the journal fences a second process.
        case resume
        /// Its tile exists but its content is gone: the worker is there, so the receipt follows.
        case attach
        /// A launch began and left no tile; whether a process runs must be looked at.
        case checkProcess
        /// A device's start failed and its question is open again: the answer decides.
        case waitForDevice
        case decline(String)
        case unresolved(String)
    }

    nonisolated static func isDue(_ receipt: ExternalDelegationReceipt, inFlight: Bool, now: Date) -> Bool {
        receipt.state == .approved && !inFlight && now.timeIntervalSince(receipt.updatedAt) >= settleGrace
    }

    nonisolated static func resolution(
        hasContent: Bool, resumes: Int, launch: NativeInstructionReceipt?, tileExists: Bool,
        requiresDevice: Bool = false, deviceQuestionOpen: Bool = false,
    ) -> Resolution {
        // The same line `externalStartEnd` draws: a failed launch past these may have run a process.
        if let launch, launch.phase == .failed, [.planned, .launching].contains(launch.launchState) {
            return .decline(launch.detail ?? "Der Start schlug fehl, bevor ein Workerprozess lief.")
        }
        if tileExists {
            guard hasContent else { return .attach }
            return resumes < resumeLimit ? .resume : .unresolved(
                "Die Kachel steht, aber der Auftrag ließ sich in \(resumes) Versuchen nicht übergeben. "
                    + "Nicht blind neu senden, erst die Kachel prüfen.",
            )
        }
        let begun = launch.map { $0.launchState != .planned } ?? false
        guard !begun else { return .checkProcess }
        guard hasContent else {
            return launch == nil ? .decline(lostContent) : .unresolved(
                "Start geplant, aber sein Inhalt fehlt; es lief kein Workerprozess. Nicht blind neu senden.",
            )
        }
        guard !requiresDevice else { return deviceQuestionOpen ? .waitForDevice : .decline(deviceApprovalLost) }
        return resumes < resumeLimit ? .resume : .decline(
            "Der Start gelang in \(resumes) Versuchen nicht; kein Workerprozess gestartet. Neu senden mit "
                + "cockpit_delegate ist erlaubt.",
        )
    }

    nonisolated static let deviceApprovalLost = "Die Freigabe vom Gerät gilt nur für einen Startversuch, und der wurde "
        + "unterbrochen; kein Workerprozess gestartet. Neu senden mit cockpit_delegate ist erlaubt."

    nonisolated static let lostContent = "Der Start ging bei einem Neustart des Cockpits verloren; es lief kein "
        + "Workerprozess und der Auftragstext wurde damals nicht gesichert. Neu senden mit cockpit_delegate ist "
        + "erlaubt."
    static let notStarted = "Kein Workerprozess gestartet: Ein Neustart des Cockpits unterbrach den Start. "
        + "Neu senden mit cockpit_delegate ist erlaubt."
    static let unprovable = "Start durch einen Neustart des Cockpits unterbrochen; ein Workerprozess lässt sich weder "
        + "belegen noch ausschließen. Nicht blind neu senden, erst das Ziel abgleichen."
}

extension CockpitRootView {
    /// Every approved start ends: resumed, taken up or settled. Content of settled starts goes here.
    func resolveApprovedStarts(
        _ receipts: [ExternalDelegationReceipt], retained: Set<String>, in inbox: DelegationInbox, now: Date,
    ) async {
        // Under the launch hold no start is replayed, settled or counted; its content stays retained.
        guard !recoveryDecisionGate.holdsAutomaticWork else { return }
        let approved = receipts.filter { $0.state == .approved }
        let settled = retained.subtracting(approved.map(\.id)).subtracting(CockpitApprovedStarts.inFlight)
        if !settled.isEmpty {
            await Task.detached(priority: .utility) { settled.forEach(inbox.finishApprovedStart) }.value
        }
        for receipt in approved where CockpitApprovedStarts.isDue(
            receipt, inFlight: CockpitApprovedStarts.inFlight.contains(receipt.id), now: now,
        ) {
            await resolveApprovedStart(receipt.id, in: inbox, now: now)
        }
    }

    private func resolveApprovedStart(_ id: String, in inbox: DelegationInbox, now: Date) async {
        let launch: NativeInstructionReceipt?
        do {
            launch = try await NativeInstructionJournal.shared.lookup("worker-handoff:" + id)?.receipt
        } catch { return } // An unreadable journal proves nothing; the next pass reads it again.
        // Read here, not from the pass's snapshot: the journal lookup and earlier starts took their time.
        let (current, start) = await Task.detached(priority: .utility) { () -> (
            ExternalDelegationReceipt?, CockpitApprovedStart?
        ) in (inbox.externalReceipt(id: id), inbox.approvedStart(id: id)) }.value
        guard let receipt = current, receipt.state == .approved else { return }
        let tile = launch.flatMap { launch in workspaceSessions.first { $0.id == launch.target.sessionID } }
        let tileExists = tile.map { session in launch.map { Self.plannedWorkerMatches($0, session: session) } == true }
            ?? false
        switch CockpitApprovedStarts.resolution(
            hasContent: start != nil, resumes: start?.resumes ?? 0, launch: launch, tileExists: tileExists,
            requiresDevice: start?.requiresDevice == true,
            deviceQuestionOpen: CockpitWorkerLinks.shared.approvals.contains { $0.id == id },
        ) {
        case .resume:
            guard let start, !awaitsDelegatingLead(start, now: now) else { return }
            resumeApprovedStart(start, receipt: receipt, in: inbox)
        case .waitForDevice:
            return
        case .attach:
            var started = receipt
            (started.state, started.sessionID, started.hostWait) = (.started, tile?.id.rawValue.uuidString, nil)
            Self.saveExternalReceipt(&started, in: inbox)
        case let .decline(reason):
            await endApprovedStart(receipt, state: .declined, reason: reason, in: inbox)
        case let .unresolved(reason):
            await endApprovedStart(receipt, state: .unknown, reason: reason, in: inbox)
        case .checkProcess:
            await settleInterruptedLaunch(receipt, in: inbox, now: now)
        }
    }

    /// A lead comes back after the Cockpit, process first and its context later; the start waits for the
    /// whole fence to hold. A lead that keeps failing it hears why: the fence itself is not relaxed.
    private func awaitsDelegatingLead(_ start: CockpitApprovedStart, now: Date) -> Bool {
        guard let pending = start.pending, pending.projectLead != nil,
              !CockpitDelegationStates.leadWaitOver(now: now) else { return false }
        return (try? projectLeadDelegationOperation(pending, registerAuthority: false)) == nil
    }

    private func resumeApprovedStart(
        _ start: CockpitApprovedStart, receipt: ExternalDelegationReceipt, in inbox: DelegationInbox,
    ) {
        var start = start
        start.resumes += 1
        guard (try? inbox.retainApprovedStart(start, id: receipt.id)) != nil else { return }
        let resumed = start
        CockpitApprovedStarts.inFlight.insert(receipt.id)
        ClaudeAPISessionSupport.noteDelegation(receipt.id, explicit: start.explicitAccount) { _ in true }
        CockpitOrchestrationLog.logger.notice(
            "delegation \(receipt.id, privacy: .public) resumed its approved start, attempt \(start.resumes)",
        )
        Task {
            defer { CockpitApprovedStarts.inFlight.remove(receipt.id) }
            if let pending = resumed.pending {
                await resumeApprovedSessionDelegation(pending, in: inbox)
            } else if let request = resumed.request {
                await resumeApprovedExternalDelegation(request, action: resumed.action, receipt: receipt, in: inbox)
            } else {
                await endApprovedStart(receipt, state: .declined, reason: CockpitApprovedStarts.lostContent, in: inbox)
            }
        }
    }

    private func resumeApprovedExternalDelegation(
        _ request: DelegationRequest, action: OrchestratorAction, receipt: ExternalDelegationReceipt,
        in inbox: DelegationInbox,
    ) async {
        do {
            // An approved start read back from the inbox is a board start only as this run's own click (TC#36).
            guard !CockpitBoardStart.isUnclicked(request) else {
                throw ExternalDelegationRefusal(String(localized: "Die external_agent_id ist ungültig.", bundle: .main))
            }
            let project = try Self.externalDelegationProject(for: request, in: projectController.listedProjects)
            await startExternalWorker(action, receipt: receipt, inbox: inbox, request: request, project: project)
        } catch {
            await endApprovedStart(receipt, state: .declined, reason: error.localizedDescription, in: inbox)
        }
    }

    /// No journal record of a process, or a launch that cannot have spawned one, may be declined;
    /// anything else stays unknown. Only a host that cannot be read is asked again.
    private func settleInterruptedLaunch(
        _ receipt: ExternalDelegationReceipt, in inbox: DelegationInbox, now: Date,
    ) async {
        let intent = "worker-handoff:" + receipt.id, journal = NativeInstructionJournal.shared
        guard let known = try? await journal.lookup(intent),
              !awaitsRelaunch(of: receipt.id, worker: known.receipt.target.sessionID) else { return }
        try? await journal.markLaunchUnknown(intent)
        guard let record = try? await journal.lookup(intent) else { return }
        let target = record.receipt.target.sessionID
        let tile = workspaceSessions.contains { $0.id == target } || runtimeStore.runtime(for: target) != nil
        let host = TerminalHostClient.bundled()
        // No host socket proves no hosted process; an unreachable host proves nothing.
        let keys = await Task.detached(priority: .utility) { () -> Set<String>? in
            guard let host else { return nil }
            return (try? host.sessionsIfPresent() ?? []).map { Set($0.map(\.key)) }
        }.value
        guard let keys else {
            // Past the wait an unreadable host stays unproven; the receipt says so instead of waiting on.
            guard now.timeIntervalSince(receipt.updatedAt) >= ExternalDelegationReceipt.stallAge else { return }
            return await endApprovedStart(receipt, state: .unknown, reason: CockpitApprovedStarts.unprovable, in: inbox)
        }
        guard CockpitHostQueuedStartRecovery.provesNoStart(record.receipt, tileExists: tile, hostKeys: keys),
              await (try? journal.transition(
                  intent, to: .failed, detail: CockpitApprovedStarts.notStarted, expectedReceipt: record.receipt,
              )) != nil else {
            return await endApprovedStart(receipt, state: .unknown, reason: CockpitApprovedStarts.unprovable, in: inbox)
        }
        await endApprovedStart(receipt, state: .declined, reason: CockpitApprovedStarts.notStarted, in: inbox)
        if let plan = record.receipt.launchPlan, let branch = plan.branch,
           let project = projectController.listedProjects.first(where: { $0.id == record.receipt.target.projectID }) {
            await removeUntouchedWorkerWorktree(
                plan.workingDirectory, branch: branch, repository: project.canonicalPath,
            )
        }
    }

    /// The one end of an approved start this pass settles; the requester hears it once.
    func endApprovedStart(
        _ receipt: ExternalDelegationReceipt, state: ExternalDelegationReceipt.State, reason: String,
        in inbox: DelegationInbox,
    ) async {
        let id = receipt.id, expected = receipt.state
        // Only the state this was decided on is replaced: a report that arrived since stays.
        let saved = await Task.detached(priority: .utility) { () -> ExternalDelegationReceipt? in
            guard var ended = inbox.externalReceipt(id: id), ended.state == expected else { return nil }
            (ended.state, ended.hostWait) = (state, nil)
            ended.reason = ExternalDelegationReceipt.redactedSummary(reason)
            ended.ownerNotifiedAt = Date()
            ended.updatedAt = Date()
            return (try? inbox.save(ended)) == nil ? nil : ended
        }.value
        guard let ended = saved else { return }
        // A reason can carry a path or a project name; it stays on the receipt.
        CockpitOrchestrationLog.logger.notice(
            "delegation \(receipt.id, privacy: .public) settled: \(state.rawValue, privacy: .public)",
        )
        if state == .declined, receipt.externalAgentID.isEmpty {
            await orchestration?.cancelDelegationIntake(delegationID: receipt.id, reason: reason)
        }
        await notifyDelegationOwner(ended, "[Cockpit] Auftrag \(receipt.id) (\(state.rawValue)): \(reason)")
    }
}
