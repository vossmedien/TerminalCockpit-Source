import CodexAPI
import CoreDomain
import Foundation
import ProjectFeature
import SessionFeature

@MainActor
final class CockpitModelCapacityRecovery {
    static let shared = CockpitModelCapacityRecovery()

    final class Episode {
        let id = UUID()
        let identity: String
        var policy = CodexModelCapacityRetry()
        var intentID: String?
        var goal: CodexThreadGoalSnapshot?
        var notifiedLeads = Set<String>()

        init(identity: String) {
            self.identity = identity
        }
    }

    var episodes: [SessionID: Episode] = [:]
    var observations: [SessionID: CodexModelCapacityObservation] = [:]

    enum PreflightHold: String {
        case commandsUnavailable, goalReadFailed, goalIneligible, episodeChanged
    }

    static func identity(_ session: WorkspaceSession, lifecycle: TerminalLifecycleController) -> String? {
        guard let pid = lifecycle.processIdentifier, let started = ProcessAncestry.startDate(of: pid),
              let thread = session.threadID else { return nil }
        return "\(session.accountID.rawValue)/\(thread)/\(session.model)/\(pid)/\(started.timeIntervalSince1970)"
    }

    static func command(for goal: CodexThreadGoalSnapshot?) -> String? {
        guard let goal else { return "Fahre fort." }
        // Explicit user authorization is limited to this current native capacity failure.
        // Other blocked goals and all manual/budget/quota pauses retain their old boundary.
        return [.active, .blocked].contains(goal.state) ? "/goal resume" : nil
    }

    static func unconfirmedAttempt(
        in receipts: [NativeInstructionReceipt], target: NativeInstructionTarget,
    ) -> NativeInstructionReceipt? {
        receipts.first {
            $0.authorizationScope == "capacity" && $0.target == target
                && [.waiting, .sending, .submitted, .unknown].contains($0.phase)
        }
    }

    static func coordinatorPauseApplies(pausedByUser: Bool, supervised: Bool, boundLeadOwner: Bool) -> Bool {
        pausedByUser && supervised && !boundLeadOwner
    }
}

extension CockpitRootView {
    func refreshModelCapacityRecovery() {
        guard isPrimaryWindow else { return }
        configureNativeInstructionAuthorization(namespace: "capacity") { receipt in
            await modelCapacityAuthorization(receipt)
        }
        configureNativeInstructionAcceptance(namespace: "capacity") { receipt in
            await modelCapacityAcceptance(receipt)
        }
        let state = CockpitModelCapacityRecovery.shared
        let live = Set(workspaceSessions.filter { !$0.isClaudeSession }.map(\.id))
        state.episodes = state.episodes.filter { live.contains($0.key) }
        state.observations = state.observations.filter { live.contains($0.key) }
        for session in workspaceSessions where !session.isClaudeSession {
            observeModelCapacity(session)
        }
    }

    private func observeModelCapacity(_ session: WorkspaceSession) {
        let state = CockpitModelCapacityRecovery.shared
        guard let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
              let identity = CockpitModelCapacityRecovery.identity(session, lifecycle: runtime.lifecycle) else {
            state.episodes[session.id] = nil
            return
        }
        let lifecycle = runtime.lifecycle
        let assessment = CodexModelCapacityError.assessment(in: lifecycle.liveScreenText)
        let error = assessment == .current
        let waiting = CockpitNativeQuestions.entry(for: session, runtime: runtime)?.snapshot
        let liveScreen = lifecycle.showsLiveScreen
        var observation = state.observations[session.id] ?? .init()
        let record = observation.shouldRecord(
            identity: identity, liveScreen: liveScreen, waitingAvailable: waiting != nil,
        )
        state.observations[session.id] = observation
        if record {
            recordModelCapacityObservation(session, assessment: assessment, liveScreen: liveScreen, waiting: waiting)
        }
        if state.episodes[session.id]?.identity != identity {
            state.episodes[session.id] = error ? .init(identity: identity) : nil
        }
        guard let episode = state.episodes[session.id] else { return }
        reconcileCapacityAttempt(episode)
        let ready = episode.policy.observe(error: error, lastUserKey: lifecycle.lastUserKeystroke, now: Date())
        if !error, episode.policy.observedAt == nil {
            state.episodes[session.id] = nil
            return
        }
        guard ready, episode.intentID == nil else { return }
        episode.policy.begin()
        Task { await enqueueCapacityAttempt(session, episode: episode) }
    }

    private func reconcileCapacityAttempt(_ episode: CockpitModelCapacityRecovery.Episode) {
        guard let id = episode.intentID, let receipt = nativeInstructionReceipt(intentID: id) else { return }
        applyCapacityReceipt(receipt, episode: episode)
    }

    private func applyCapacityReceipt(
        _ receipt: NativeInstructionReceipt, episode: CockpitModelCapacityRecovery.Episode,
    ) {
        switch receipt.phase {
        case .accepted, .resultSubmitted, .verified:
            episode.intentID = nil
            episode.policy.finish(confirmed: true, now: Date())
        case .unknown, .failed, .rejected:
            episode.intentID = nil
            episode.policy.stop()
        case .waiting, .sending, .submitted:
            break
        }
    }

    private func enqueueCapacityAttempt(
        _ session: WorkspaceSession, episode: CockpitModelCapacityRecovery.Episode,
    ) async {
        guard let commands = sessionCommands, let threadID = session.threadID else {
            holdCapacityPreflight(session, episode: episode, reason: .commandsUnavailable)
            return
        }
        do {
            let target = await nativeInstructionTarget(session)
            if let previous = CockpitModelCapacityRecovery.unconfirmedAttempt(
                in: NativeInstructionJournal.shared.records.values.map(\.receipt), target: target,
            ) {
                episode.policy.stop()
                await notifyLeadOfModelCapacity(session, episode: episode, receipt: previous)
                return
            }
            episode.goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: threadID)
            guard CockpitModelCapacityRecovery.shared.episodes[session.id] === episode else {
                holdCapacityPreflight(session, episode: episode, reason: .episodeChanged)
                return
            }
            guard let command = CockpitModelCapacityRecovery.command(for: episode.goal) else {
                holdCapacityPreflight(session, episode: episode, reason: .goalIneligible)
                return
            }
            let intent = "capacity:\(episode.id.uuidString):\(episode.policy.attempts)"
            episode.intentID = intent
            let receipt = await enqueueNativeInstruction(
                intentID: intent, payloadIdentity: intent, text: command, into: session,
                authorizationID: intent, authorizationScope: "capacity",
            )
            applyCapacityReceipt(receipt, episode: episode)
            await notifyLeadOfModelCapacity(session, episode: episode, receipt: receipt)
        } catch {
            holdCapacityPreflight(session, episode: episode, reason: .goalReadFailed)
        }
    }

    private func holdCapacityPreflight(
        _ session: WorkspaceSession, episode: CockpitModelCapacityRecovery.Episode,
        reason: CockpitModelCapacityRecovery.PreflightHold,
    ) {
        episode.policy.stop()
        let goalState = episode.goal?.state.rawValue ?? "unavailable"
        CockpitOrchestrationLog.logger.notice(
            """
            capacity preflight held session=\(session.id.rawValue, privacy: .public) \
            episode=\(episode.id, privacy: .public) reason=\(reason.rawValue, privacy: .public) \
            goal=\(goalState, privacy: .public); no input queued
            """,
        )
    }

    private func modelCapacityAuthorization(_ receipt: NativeInstructionReceipt) async -> NativeInstructionReadiness {
        guard let session = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }),
              let episode = CockpitModelCapacityRecovery.shared.episodes[session.id],
              let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle,
              let observedAt = episode.policy.observedAt, let orchestration,
              capacitySessionIsCurrent(receipt, episode: episode, lifecycle: lifecycle, observedAt: observedAt)
        else { return .reject("Der Kapazitätsfehler ist nicht mehr unverändert aktuell.") }
        let goal = episode.goal
        let reserve = orchestration.state.settings.accountReserves?.first { $0.accountID == session.accountID }
        let workReserve = CockpitAccountWorkReserve.shared.reserves[session.accountID]
        guard !capacityPausedByUser(session.id) else { return .reject("Der Orchestrator wurde manuell pausiert.") }
        guard CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil,
              await orchestration.quotaPermitsGoalResume(accountID: session.accountID) else {
            return .reject("Kontingent oder Accountreserve erlaubt keine Fortsetzung.")
        }
        do {
            guard let threadID = session.threadID, let commands = sessionCommands,
                  try await commands.readThreadGoal(accountID: session.accountID, threadID: threadID) == goal,
                  CockpitModelCapacityRecovery.command(for: goal) != nil else {
                return .reject("Das native Ziel wurde inzwischen geändert oder pausiert.")
            }
        } catch { return .wait("Der native Zielzustand konnte noch nicht bestätigt werden.") }
        guard await orchestration.quotaPermitsGoalResume(accountID: session.accountID) else {
            return .reject("Kontingent oder Accountreserve erlaubt keine Fortsetzung.")
        }
        // No await after this final fence: quota and goal reads cannot authorize an older episode.
        guard capacitySessionIsCurrent(receipt, episode: episode, lifecycle: lifecycle, observedAt: observedAt),
              episode.goal == goal, !capacityPausedByUser(session.id),
              capacityReserveIsCurrent(session.accountID, reserve: reserve, workReserve: workReserve)
        else { return .reject("Die Sitzung wurde während der Prüfung geändert.") }
        return .ready
    }

    private func capacitySessionIsCurrent(
        _ receipt: NativeInstructionReceipt, episode: CockpitModelCapacityRecovery.Episode,
        lifecycle: TerminalLifecycleController, observedAt: Date,
    ) -> Bool {
        guard !Task.isCancelled,
              let session = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }),
              !scopeStopped(session), !CockpitManualGoalPauses.holds(session),
              session.accountID == receipt.target.accountID, session.threadID == receipt.target.threadID,
              CockpitModelCapacityRecovery.shared.episodes[session.id] === episode,
              episode.intentID == receipt.intentID, !episode.policy.stopped,
              episode.policy.observedAt == observedAt,
              runtimeStore.runtime(for: session.id)?.lifecycle === lifecycle, lifecycle.isRunning,
              CockpitModelCapacityRecovery.identity(session, lifecycle: lifecycle) == episode.identity,
              lifecycle.lastUserKeystroke.map({ $0 < observedAt }) ?? true,
              CodexModelCapacityError.isCurrent(in: lifecycle.liveScreenText) else { return false }
        return true
    }

    private func capacityPausedByUser(_ sessionID: SessionID) -> Bool {
        CockpitModelCapacityRecovery.coordinatorPauseApplies(
            pausedByUser: CockpitRunningSessionMemory.isOrchestrationPausedByUser,
            supervised: orchestration?.state.tasks.contains {
                $0.responsibleSession?.sessionID == sessionID
            } == true,
            boundLeadOwner: capacityHasBoundLeadOwner(sessionID),
        )
    }

    private func capacityHasBoundLeadOwner(_ sessionID: SessionID) -> Bool {
        guard let session = workspaceSessions.first(where: { $0.id == sessionID }),
              let link = CockpitWorkerLinks.shared.links[sessionID], !link.reported,
              let intent = link.handoff?.intentID,
              let receipt = NativeInstructionJournal.shared.records[intent]?.receipt,
              receipt.authorizationScope == "worker-handoff", receipt.launchState == .bound,
              let plan = receipt.launchPlan, let lead = runningProjectLead(of: session.projectID),
              let owner = orchestration?.state.settings.projectLeads?.first(where: {
                  $0.projectID == session.projectID && $0.sessionID == lead.id
              }), lead.projectID == session.projectID,
              owner.accountID == lead.accountID, owner.historyAccountID == lead.effectiveHistoryAccountID,
              owner.threadID == lead.threadID,
              lead.id == link.parent, plan.parentSessionID == lead.id,
              plan.parentAccountID == lead.accountID, let thread = lead.threadID, plan.parentThreadID == thread,
              receipt.target.accountID == session.accountID,
              Self.plannedWorkerMatches(receipt, session: session) else { return false }
        return true
    }

    private func capacityReserveIsCurrent(
        _ accountID: AccountID, reserve: OrchestrationAccountReserve?, workReserve: OrchestrationAccountReserve?,
    ) -> Bool {
        guard let orchestration, CockpitAccountWorkReserve.shared.blocked[accountID] == nil,
              CockpitAccountWorkReserve.shared.reserves[accountID] == workReserve,
              orchestration.state.settings.accountReserves?.first(where: { $0.accountID == accountID }) == reserve
        else { return false }
        return reserve.map { orchestration.quotaStatuses[accountID]?.permits($0) == true } ?? true
    }
}
