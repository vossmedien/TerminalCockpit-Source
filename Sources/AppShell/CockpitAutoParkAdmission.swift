import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitRootView {
    func readAutoParkGoal(_ session: WorkspaceSession) async throws -> CodexThreadGoalSnapshot? {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        guard let commands = sessionCommands, let thread = session.threadID else { throw SessionInputNotWanted() }
        let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: thread)
        guard CockpitGlobalStopPolicy.shared.isCurrent(permit), workspaceSessions.contains(where: {
            CockpitSessionReopenControl.sameBinding(session, $0)
                && $0.effectiveHistoryAccountID == session.effectiveHistoryAccountID
        }) else { throw SessionInputNotWanted() }
        return goal
    }

    /// A candidate only. The actual native parent contract is checked before releasing any latch.
    func hasAutoParkCandidate(
        _ note: ExternalSessionNote, receipt: OrchestratorMessageReceipt, target: WorkspaceSession,
    ) -> Bool {
        receipt.phase == .queued && receipt.request.caller.isManaged && note.delegationID != nil
            && CockpitScopeStopLatch.shared.autoPark(for: target.id).map {
                $0.matches(target) && [.parked, .restoring].contains($0.phase)
            } == true
    }

    func requireAutoParkContext(
        _ proof: CockpitAutoParkProof, target: WorkspaceSession, authority: CockpitSessionNoteAuthority,
        launch: NativeInstructionReceipt, permit: CockpitGlobalStopPermit,
    ) throws {
        guard CockpitGlobalStopPolicy.shared.isCurrent(permit) else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_AUTO_PARK_GLOBAL_STOP_CHANGED")
        }
        try requireAutoParkTarget(proof, target: target)
        guard let source = workspaceSessions.first(where: { authority.source.matches($0) }),
              !CockpitManualGoalPauses.holds(source),
              let link = CockpitWorkerLinks.shared.links[target.id],
              let current = try? CockpitSessionNoteAuthority(
                  source: source, target: target, link: link, receipt: launch,
                  showedEarlier: { Self.tileShowed(source.id, accountID: $0, threadID: $1) },
              ), current == authority
        else { throw CockpitExternalNoteAdmission.rejected("NOTE_AUTO_PARK_PARENT_BINDING_CHANGED") }
        guard (try? CockpitScopeStopLatch.shared.requireWorkAllowed(session: source.id, project: source.projectID)) !=
            nil
        else { throw CockpitExternalNoteAdmission.rejected("NOTE_AUTO_PARK_PARENT_STOPPED") }
        guard CockpitAccountWorkReserve.shared.blocked[source.accountID] == nil,
              CockpitAccountWorkReserve.shared.blocked[target.accountID] == nil else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_AUTO_PARK_ACCOUNT_RESERVE_HELD")
        }
        try CockpitAccountWorkReserve.shared.requireWork(source.accountID)
        try CockpitAccountWorkReserve.shared.requireWork(target.accountID)
    }

    /// Keep the actual SQL result in this operation, independent of the bounded display projection.
    func readAutoParkLaunch(
        _ authority: CockpitSessionNoteAuthority, journal: NativeInstructionJournal? = nil,
    ) async throws -> NativeInstructionReceipt {
        let journal = journal ?? .shared
        guard let launch = try await journal.lookup(authority.handoff.intentID)?.receipt,
              launch.receiptID == authority.launchReceiptID, launch.nativeTurnID == authority.launchTurnID,
              launch.launchPlan == authority.launchPlan else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_AUTO_PARK_ORIGINAL_LAUNCH_UNAVAILABLE")
        }
        return launch
    }

    func requireAutoParkTarget(_ proof: CockpitAutoParkProof, target: WorkspaceSession) throws {
        guard isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_CONSUMER_NOT_READY")
        }
        guard !isChatSession(target.id) else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_TARGET_IS_CHAT")
        }
        guard !CockpitManualGoalPauses.holds(target) else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_TARGET_MANUALLY_PAUSED")
        }
        guard proof.matches(target), workspaceSessions.contains(where: { proof.matches($0) }) else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_AUTO_PARK_TARGET_BINDING_CHANGED")
        }
        guard CockpitScopeStopLatch.shared.autoPark(for: target.id) == proof else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_AUTO_PARK_PROOF_CHANGED")
        }
        guard !CockpitScopeStopLatch.shared.isStopped(project: target.projectID) else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_TARGET_PROJECT_STOPPED")
        }
        guard !CockpitScopeStopCenter.shared.blocksRestore(session: target.id, project: target.projectID) else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_TARGET_STOP_IN_PROGRESS")
        }
        guard !questionCenter.blocksNativeInput(to: target.id) else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_WAITING_FOR_USER")
        }
    }

    func requireAutoParkGoal(
        _ proof: CockpitAutoParkProof, target: WorkspaceSession, note: ExternalSessionNote,
    ) async throws {
        guard let expected = proof.goal, note.targetGoalCreatedAt == expected.createdAt else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_AUTO_PARK_ORIGINAL_GOAL_BINDING_REQUIRED")
        }
        guard let commands = sessionCommands, let thread = target.threadID else {
            throw CockpitExternalNoteAdmission.waiting("NOTE_AUTO_PARK_NATIVE_GOAL_READER_UNAVAILABLE")
        }
        let goal: CodexThreadGoalSnapshot?
        do { goal = try await commands.readThreadGoal(accountID: target.accountID, threadID: thread) }
        catch { throw CockpitExternalNoteAdmission.waiting("NOTE_AUTO_PARK_NATIVE_GOAL_UNREADABLE") }
        if goal?.state == .paused {
            throw CockpitExternalNoteAdmission.rejected("NOTE_AUTO_PARK_NATIVE_GOAL_PAUSED")
        }
        if goal?.state == .budgetLimited {
            throw CockpitExternalNoteAdmission.rejected("NOTE_AUTO_PARK_NATIVE_GOAL_BUDGET_LIMITED")
        }
        guard expected.matches(goal) else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_AUTO_PARK_ORIGINAL_GOAL_CHANGED")
        }
    }

    /// Revalidated at the existing journal's final authorization; this grants no new sender role.
    func authorizeAutoParkNote(
        _ receipt: OrchestratorMessageReceipt, note: ExternalSessionNote, target: WorkspaceSession,
        native: NativeInstructionReceipt,
    ) async throws {
        try requireExternalNoteAllowed(target)
        guard let proof = CockpitScopeStopLatch.shared.autoPark(for: target.id),
              proof.owner?.requestID == receipt.request.id else { return }
        guard let authority = try await sessionNoteAuthority(note, caller: receipt.request.caller, target: target)
        else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_AUTO_PARK_CURRENT_PARENT_REQUIRED")
        }
        guard proof.phase == .restored, let process = proof.process else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_AUTO_PARK_RESTORE_UNCONFIRMED")
        }
        guard proof.owner?.payloadDigest == native.payloadDigest else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_AUTO_PARK_OWNER_PAYLOAD_CHANGED")
        }
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        let launch = try await readAutoParkLaunch(authority)
        let running = try await verifiedAutoParkProcess(
            proof, note: note, caller: receipt.request.caller, target: target,
            authority: authority, launch: launch, permit: permit,
        )
        guard running == process else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_AUTO_PARK_RUNTIME_CHANGED")
        }
    }

    func verifiedAutoParkProcess(
        _ proof: CockpitAutoParkProof, note: ExternalSessionNote, caller: OrchestratorMessageCaller,
        target: WorkspaceSession, authority: CockpitSessionNoteAuthority,
        launch: NativeInstructionReceipt, permit: CockpitGlobalStopPermit,
    ) async throws -> CockpitAutoParkProof.Process {
        try requireAutoParkContext(proof, target: target, authority: authority, launch: launch, permit: permit)
        try await requireAutoParkGoal(proof, target: target, note: note)
        guard try await sessionNoteAuthority(note, caller: caller, target: target) == authority else {
            throw CockpitExternalNoteAdmission.rejected("NOTE_AUTO_PARK_PARENT_CHANGED")
        }
        try await requireAutoParkGoal(proof, target: target, note: note)
        try requireAutoParkContext(proof, target: target, authority: authority, launch: launch, permit: permit)
        let running = try runningSessionReopen(target)
        return .init(pid: running.0, birth: running.1)
    }
}
