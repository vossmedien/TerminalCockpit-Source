import CoreDomain
import Foundation

extension CockpitRootView {
    func runInboxProjection() async {
        guard isPrimaryWindow, let automation else { return }
        let wake = CockpitInboxWake.shared
        questionCenter.didChange = { wake.signal() }
        let decisionWake = Task { await CockpitInboxDecisionWake.watch() }
        defer {
            questionCenter.didChange = {}
            decisionWake.cancel()
        }
        // Abfrageschleife: ereignisgesteuert über CockpitInboxWake (Fragenzentrale, Koordinatorzustand, Abschlüsse, Entscheidungstisch), Bündelung 1 s; Grenze 60-s-Sicherheitsnetz für Eingaben ohne Signal, nur im Hauptfenster.
        while !Task.isCancelled, isPrimaryWindow {
            let ready = didBootstrapWorkspace && !CockpitRunningSessionMemory.isTerminating
            if ready {
                wake.observe(orchestration)
                guard await runInboxPass(automation) else { return }
            }
            guard ready else { try? await Task.sleep(for: CockpitInboxWake.minimumPassInterval); continue }
            // Event-driven: question center, coordinator state, invalidation and completions signal the wake;
            // 1 s coalesces bursts, 60 s is the safety net for inputs without a signal (bounded by it).
            do { try await Task.sleep(for: CockpitInboxWake.minimumPassInterval) } catch { return }
            _ = await wake.wait(timeout: CockpitInboxWake.safetyNet)
        }
    }

    /// One projection pass; false when the window or the run ended while history was read.
    private func runInboxPass(_ automation: CockpitAutomationCoordinator) async -> Bool {
        CockpitQuestionLoop.runDetached("native-questions") { await refreshNativeQuestions() }
        let sources = claudeInboxSources
        let historical = try? await CockpitClaudeInboxHistory.shared.resolutions(
            for: sources, persistence: automation.inboxProjection.persistence,
        )
        guard !Task.isCancelled, isPrimaryWindow, didBootstrapWorkspace,
              !CockpitRunningSessionMemory.isTerminating else { return false }
        // Before the projection: a question owed over a restart is the center's again, not "Verfallen".
        await restoreOwedQuestions(
            automation.inboxProjection.persistence, history: sources == claudeInboxSources ? historical : nil,
        )
        await automation.inboxProjection.refresh(.init(
            questions: inboxQuestionOccurrences,
            orchestration: orchestration?.state,
            instructionReceipts: nativeInstructionReceipts(),
            resolvedQuestions: historyBoundInboxResolutions +
                Self.leavingDesk(
                    sources == claudeInboxSources ? historical ?? [] : [],
                    desk: questionCenter.trackedOccurrences, restored: questionCenter.closures.didRestore,
                ),
            completions: CockpitFinishedWork.completions,
            historicalAsyncReviews: nativeAsyncQuestionsForReview(now: Date()),
            // Only retained sessions bind; a closed or deleted session's questions are retired.
            sessionBindings: retainedEntrySessionIDs.map { retained in
                Dictionary(uniqueKeysWithValues: workspaceSessions.filter { retained.contains($0.id) }.map {
                    ($0.id, CockpitInboxSessionBinding(accountID: $0.accountID, threadID: $0.threadID))
                })
            },
        ))
        await flushCompletionAnnouncements()
        await reportOrphanedAccountSessions(automation)
        await runInboxHygiene()
        // Actions before the list: an archived entry leaves it in this pass, not the next (TC#138); an
        // answer leaves it once delivered, its wake brings the next pass.
        await runInboxActions()
        await publishInboxDecisions()
        return true
    }

    /// The transcript reads a question as left unanswered once its session took a turn that was not
    /// the user's. While the center still holds it (asked, owed, or closing: the answer from the desk is
    /// on its way into the transcript), the Inbox keeps it waiting; an answer always resolves. Until the
    /// owed questions of the last run are taken back (`restored`), nothing expires.
    static func leavingDesk(
        _ resolutions: [CockpitInboxQuestionResolution], desk: Set<String>, restored: Bool = true,
    ) -> [CockpitInboxQuestionResolution] {
        resolutions.filter { $0.isAnswered || restored && !desk.contains($0.occurrenceID) }
    }

    var inboxQuestionOccurrences: [CockpitInboxQuestionOccurrence] {
        questionCenter.desk.compactMap { inboxQuestionOccurrence($0) }
    }

    var claudeInboxSources: [CockpitClaudeInboxSource] {
        workspaceSessions.compactMap { session in
            guard session.isClaudeSession, let thread = session.threadID else { return nil }
            return .init(
                sessionID: session.id, accountID: session.accountID, threadID: thread,
                directory: URL(fileURLWithPath: session.path),
                configuration: ClaudeAccountsController.shared.configurationDirectory(for: session.accountID),
            )
        }
    }

    /// Enrich only still-matching source identities; absence never supplies closure evidence.
    var historyBoundInboxResolutions: [CockpitInboxQuestionResolution] {
        resolvedInboxQuestionOccurrences.compactMap { value in
            guard let session = workspaceSessions.first(where: {
                $0.id == value.sessionID && $0.accountID == value.accountID && $0.threadID == value.threadID
            }) else { return nil }
            var bound = value
            bound.historyAccountID = session.effectiveHistoryAccountID
            bound.projectID = session.projectID
            return bound
        }
    }

    func inboxQuestionOccurrence(_ question: CockpitQuestion) -> CockpitInboxQuestionOccurrence? {
        guard let occurrenceID = question.occurrenceID, !occurrenceID.isEmpty,
              let session = workspaceSessions.first(where: { $0.id == question.sessionID })
        else { return nil }
        let askedAt = question.askedAt ?? Date()
        guard askedAt.timeIntervalSince1970.isFinite else { return nil }
        let taskID: OrchestrationTaskID?
        let sourceID: String?
        switch question.route {
        case let .orchestration(id): taskID = id; sourceID = nil
        case let .delegation(id): taskID = nil; sourceID = id
        default: taskID = nil; sourceID = nil
        }
        // A declared Claude dialog is one occurrence (its tool-use ID) on every page: the page key came
        // and went with the screen and split it into two inbox entries 10 s apart (13.10.2026).
        return .init(
            provider: automationProvider(for: session.accountID), occurrenceID: occurrenceID,
            accountID: session.accountID, projectID: session.projectID,
            sessionID: session.id, threadID: session.threadID, taskID: taskID,
            questionID: sourceID ?? occurrenceID,
            dialogKey: question.dialog == nil ? question.dialogOccurrenceKey : nil, sourceLabel: question.asker,
            text: question.question, askedAt: askedAt,
        )
    }
}
