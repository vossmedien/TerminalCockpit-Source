import AutomationDomain
import CoreDomain
import Foundation
import SchedulingFeature

extension CockpitRootView {
    func scheduledReadiness(_ action: ScheduledAction, _ run: ScheduledRun) async -> ScheduledReadiness {
        await scheduledReadiness(action, run, awaitingSubmission: false)
    }

    private func scheduledReadiness(
        _ action: ScheduledAction, _ run: ScheduledRun, awaitingSubmission: Bool,
    ) async -> ScheduledReadiness {
        guard isPrimaryWindow, didBootstrapWorkspace, !CockpitRunningSessionMemory.isTerminating else {
            return .wait("Das Hauptfenster wird noch wiederhergestellt.")
        }
        guard Date() <= run.claimedAt.addingTimeInterval(Double(action.deliveryWindowSeconds)) else {
            return .reject("Das Zustellungsfenster ist abgelaufen.")
        }
        switch action.target {
        case let .session(expected):
            guard let session = workspaceSessions.first(where: { $0.id == expected.sessionID }),
                  session.projectID == expected.projectID, session.accountID == expected.accountID,
                  session.threadID == expected.threadID, automationProvider(for: session.accountID) == expected.provider
            else { return .reject("Die feste Zielsession wurde geschlossen oder geändert.") }
            if let reason = automaticAccountWorkRefusal(session.accountID, excluding: session.id) {
                return .wait(reason)
            }
            return await scheduledSessionReadiness(session, action: action, awaitingSubmission: awaitingSubmission)
        case .project, .orchestrator:
            if CockpitRunningSessionMemory.isOrchestrationPausedByUser || orchestration?.isPaused != false {
                return .wait("Der Orchestrator ist pausiert.")
            }
            guard orchestration?.state.settings.mode == .steer else {
                return .wait("Die Projektdelegation wartet auf den Steuerungsmodus.")
            }
            if case .project = action.target {
                return await scheduledProjectReadiness(action, run)
            }
            return scheduledOrchestratorReadiness(action, run)
        }
    }

    func scheduledProjectReadiness(
        _ action: ScheduledAction, _ run: ScheduledRun, journal: NativeInstructionJournal = .shared,
    ) async -> ScheduledReadiness {
        if let receipt = journal.records[run.id]?.receipt, receipt.launchState == .bound {
            // The existing worker owns its slot. Revalidate its exact binding instead of selecting
            // another worker/account and counting the original as a competing new launch.
            switch await scheduledWorkerAuthorization(action, run, receipt) {
            case .ready: return .ready
            case let .wait(reason): return .wait(reason)
            case let .reject(reason): return .reject(reason)
            }
        }
        return scheduledWorkerReadiness(action, run)
    }

    func scheduledSessionReadiness(
        _ session: WorkspaceSession, action: ScheduledAction, awaitingSubmission: Bool,
        permitsProvisionalThread: Bool = false,
    ) async -> ScheduledReadiness {
        guard scheduledProjectReachable(session),
              let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle, lifecycle.isRunning else {
            return scheduledConnectionWait(session)
        }
        if let reason = scheduledSessionConfiguration(session, action: action) {
            return reason
        }
        if questionCenter.waitingSessionIDs.contains(session.id) || ClaudeActivityMonitor.shared
            .asksInProse(session.id) {
            return .wait("Die Session wartet auf eine Antwort; Ignorieren beantwortet sie nicht.")
        }
        if !session.isClaudeSession {
            guard let commands = sessionCommands, session.threadID != nil || permitsProvisionalThread else {
                return .wait("Der native Thread ist noch nicht verfügbar.")
            }
            do {
                if let thread = session.threadID,
                   let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: thread),
                   [.paused, .usageLimited, .budgetLimited].contains(goal.state) {
                    return .wait("Das native Ziel ist pausiert oder hat sein Budget erreicht.")
                }
            } catch { return .wait("Der aktuelle native Zielzustand konnte noch nicht gelesen werden.") }
        }
        if !awaitingSubmission {
            guard await takesQueuedInput(session, lifecycle: lifecycle),
                  ClaudeInputBox.draft(in: lifecycle.liveInputScreenText) == nil else {
                return .wait("Die Session arbeitet oder enthält einen Nutzerentwurf.")
            }
        }
        return .ready
    }

    private func scheduledProjectReachable(_ session: WorkspaceSession) -> Bool {
        projectController.listedProjects
            .contains(where: { $0.id == session.projectID && projectController.isReachable($0) })
    }

    /// A due schedule wakes its sleeping target; the run waits and is delivered once the original runs.
    private func scheduledConnectionWait(_ session: WorkspaceSession) -> ScheduledReadiness {
        guard scheduledProjectReachable(session), wakeSleepingSession(session.id, trigger: .schedule) else {
            return .wait("Projekt oder native Session ist noch nicht verbunden.")
        }
        return .wait("Die Session schläft und wird für den Zeitplan geweckt.")
    }

    private func scheduledSessionConfiguration(
        _ session: WorkspaceSession, action: ScheduledAction,
    ) -> ScheduledReadiness? {
        if let reason = automaticAccountWorkRefusal(session.accountID, excluding: session.id) {
            return .wait(reason)
        }
        guard action.execution.accountID.map({ $0 == session.accountID }) ?? true,
              action.execution.provider.map({ $0 == automationProvider(for: session.accountID) }) ?? true else {
            return .reject("Der gewählte Account oder Anbieter passt nicht zur festen Session.")
        }
        if let model = action.execution.model, model != session.model {
            return .wait("Die feste Session verwendet noch ein anderes Modell.")
        }
        if let effort = action.execution.reasoningEffort, effort != session.reasoning {
            return .wait("Die feste Session verwendet noch eine andere Denkstufe.")
        }
        guard CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil else {
            return .wait("Die Accountreserve erlaubt aktuell keine neue Projektarbeit.")
        }
        return nil
    }

    func deliverScheduledAction(_ action: ScheduledAction, _ run: ScheduledRun) async -> ScheduledDelivery {
        if case .project = action.target {
            return await deliverScheduledWorker(action, run)
        }
        if case .orchestrator = action.target {
            return await deliverScheduledOrchestrator(action, run)
        }
        guard case let .session(target) = action.target,
              let session = revivedSession(where: { $0.id == target.sessionID }) else {
            return .failed("Die feste Zielsession ist nicht verfügbar.")
        }
        do {
            let payload = try CockpitAutomationPayload.scheduled(run)
            let receipt = await enqueueNativeInstruction(
                intentID: run.id, payloadIdentity: payload.identity, text: payload.text, into: session,
                authorizationID: run.id,
            )
            return CockpitAutomationReceipt.scheduled(receipt)
        } catch { return .failed("Der unveränderte Auftrag konnte nicht vorbereitet werden.") }
    }

    func reconcileScheduledAction(_ action: ScheduledAction, _ run: ScheduledRun) async -> ScheduledDelivery {
        if case .orchestrator = action.target {
            return await reconcileScheduledOrchestrator(run)
        }
        do {
            guard let record = try await automation?.nativeInstructions.nativeInstruction(intentID: run.id) else {
                return .unknown("Kein eindeutiger nativer Versandbeleg; keine automatische Wiederholung.")
            }
            _ = await reconcileNativeInstruction(run.id)
            guard let current = try await NativeInstructionJournal.shared.lookup(run.id),
                  current.receipt.receiptID == record.receipt.receiptID else {
                return .unknown("Der native Versandbeleg wurde während des Abgleichs geändert.")
            }
            let receipt = current.receipt
            if current.workDraft != nil, [.accepted, .resultSubmitted, .verified].contains(receipt.phase) {
                if orchestration?.currentContext(forSession: receipt.target.sessionID) == nil {
                    _ = await connectCompletedScheduledWorker(current, run: run)
                }
                guard let package = await bindScheduledInstructionWork(current) else {
                    return .waiting("Die native Annahme ist belegt; die verwaltete Arbeitspaketbindung fehlt noch.")
                }
                if !run.workPackageIDs.contains(package.id) {
                    return .accepted(receiptID: receipt.receiptID.uuidString, workPackageIDs: [package.id.rawValue])
                }
            }
            return await scheduledNativeResult(receipt)
        } catch { return .unknown("Der native Versandbeleg konnte noch nicht gelesen werden.") }
    }

    /// A stored intent is rebuilt with each block ID it records (the instruction or a goal may hold
    /// a marker of its own around the mail block); an earlier build's keeps its pre-fence mail text.
    static func scheduledPayloadMatches(
        _ run: ScheduledRun, record: NativeInstructionRecord, digest: String,
    ) throws -> Bool {
        let candidates = CockpitRelayFence.storedIDs(in: record.text).map { ($0, false) } + [(nil, true)]
        return try candidates.contains { fenceID, legacy in
            let payload = try CockpitScheduledWorkerPayload.instruction(
                run, workDraft: record.workDraft, launchPlan: record.receipt.launchPlan, legacyMail: legacy,
                fenceID: fenceID,
            )
            return nativeInstructionPayloadDigest(payloadIdentity: payload.identity, text: payload.text) == digest
        }
    }

    func scheduledNativeAuthorization(
        _ action: ScheduledAction, _ run: ScheduledRun, _ receipt: NativeInstructionReceipt,
    ) async -> NativeInstructionReadiness {
        do {
            guard let record = try await NativeInstructionJournal.shared.lookup(run.id),
                  record.receipt.receiptID == receipt.receiptID else {
                return .wait("Die dauerhafte Versandabsicht wird noch verbunden.")
            }
            guard try Self.scheduledPayloadMatches(run, record: record, digest: receipt.payloadDigest)
            else { return .reject("Der Auftrag stimmt nicht mehr mit der Versandabsicht überein.") }
        } catch { return .reject("Der gespeicherte Auftrag ist nicht mehr lesbar.") }
        // Once this intent owns its pasted text, the existing native typing guard checks that exact
        // draft before Return. Treating it as a new user draft here would prevent every submission.
        let readiness = await scheduledReadiness(action, run, awaitingSubmission: receipt.phase == .sending)
        switch readiness {
        case .ready: break
        case let .wait(reason): return .wait(reason)
        case let .reject(reason): return .reject(reason)
        }
        if case .project = action.target {
            return await scheduledWorkerAuthorization(action, run, receipt)
        }
        return .ready
    }
}
