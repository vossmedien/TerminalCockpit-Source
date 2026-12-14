import CoreDomain
import Foundation

extension OrchestrationController {
    func startEvents() {
        guard eventTask == nil else { return }
        eventTask = Task { [weak self, runtime] in
            let events = await runtime.events()
            for await event in events {
                guard !Task.isCancelled, let self else { return }
                receive(event)
            }
        }
    }

    func stopEvents() {
        eventTask?.cancel()
        eventTask = nil
        pending = []
    }

    func receive(_ event: OrchestrationRuntimeEvent) {
        guard state.settings.enabled, !isPaused else { return }
        switch event {
        case let .changed(accountID, threadID):
            OrchestrationLog.logger
                .debug("changed \(accountID.rawValue, privacy: .public) \(threadID, privacy: .public)")
            for task in state.tasks where !task.isArchived && task.responsibleSession?.accountID == accountID
                && task.responsibleSession?.threadID == threadID {
                enqueue(task.id)
                if let identity = task.responsibleSession, state.settings.selectedSessions.contains(identity) {
                    enqueueDependents(of: task.id)
                }
            }
        case .resyncRequired:
            enqueueSelected()
        case let .unavailable(accountID):
            for index in state.tasks.indices where state.tasks[index].responsibleSession?.accountID == accountID {
                state.tasks[index].snapshot.isFresh = false
            }
            // A single session server that stopped answering must not stop the whole coordinator;
            // the app reconnects through the regular resume path shortly after.
            notice = String(localized: "Die Verbindung zu einer Projektsitzung wird neu aufgebaut …", bundle: .main)
            reconnectRequested = true
        }
        scheduleEvaluation()
    }

    func enqueueSelected() {
        let selected = Set(state.settings.selectedSessions)
        var queued = Set(pending)
        for task in state.tasks where !task.isArchived {
            guard let identity = task.responsibleSession, selected.contains(identity),
                  queued.insert(task.id).inserted else { continue }
            pending.append(task.id)
        }
    }

    func enqueue(_ id: OrchestrationTaskID) {
        guard !pending.contains(id),
              let identity = state.tasks.first(where: { $0.id == id && !$0.isArchived })?.responsibleSession,
              state.settings.selectedSessions.contains(identity)
        else { return }
        pending.append(id)
    }

    func scheduleEvaluation(
        now: @escaping @MainActor @Sendable () -> Date = { Date() },
        sleep: @escaping @MainActor @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        },
    ) {
        guard workAllowed(), !isPaused, state.settings.enabled, !pending.isEmpty else { return }
        let delay = Self.evaluationDelay(since: lastCheckedAt, now: now())
        if delay > Self.eventCoalescingSeconds {
            scheduleAttentionProbe(now: now, sleep: sleep)
        }
        guard evaluationTask == nil else {
            // Native turns emit frequent events. A pending coalesced assessment is expected;
            // logging every skipped reschedule overwhelms the UI process during fleet restore.
            return
        }
        let id = UUID()
        evaluationID = id
        evaluationTask = Task { [weak self] in
            // Native Goal turns emit many tool and child updates. Coalesce their
            // read-only snapshots instead of polling every output fragment, and keep
            // model assessments apart so several finished turns share one assessment.
            do { try await sleep(delay) } catch { return }
            guard let self else { return }
            await evaluatePending()
            guard evaluationID == id else { return }
            evaluationTask = nil
            evaluationID = nil
            scheduleEvaluation(now: now, sleep: sleep)
        }
    }

    static let eventCoalescingSeconds: TimeInterval = 15
    static let minimumAssessmentSpacing: TimeInterval = 600

    static func evaluationDelay(since lastAssessment: Date?, now: Date) -> TimeInterval {
        guard let lastAssessment else { return eventCoalescingSeconds }
        let remaining = minimumAssessmentSpacing - now.timeIntervalSince(lastAssessment)
        return max(eventCoalescingSeconds, remaining)
    }

    static let urgentAssessmentSpacing: TimeInterval = 60

    static func attentionProbeDelay(since lastAssessment: Date?, now: Date) -> TimeInterval {
        max(eventCoalescingSeconds, urgentAssessmentSpacing - now.timeIntervalSince(lastAssessment ?? .distantPast))
    }

    /// A new question or completed turn can rearm this probe while the regular timer is pending.
    /// Busy or recently assessed coordinators wait; a non-urgent snapshot ends the probe until new input.
    private func scheduleAttentionProbe(
        now: @escaping @MainActor @Sendable () -> Date,
        sleep: @escaping @MainActor @Sendable (TimeInterval) async throws -> Void,
    ) {
        guard attentionProbe == nil else { return }
        attentionProbe = Task { [weak self] in
            while let self, !Task.isCancelled {
                do { try await sleep(Self.attentionProbeDelay(since: lastCheckedAt, now: now())) }
                catch { return }
                guard !Task.isCancelled else { return }
                guard workAllowed(), !isPaused, state.settings.enabled, !pending.isEmpty else {
                    attentionProbe = nil
                    return
                }
                guard attentionEvaluationReady(at: now()) else { continue }
                let expectedGeneration = generation
                let urgent = await pendingNeedsAttention()
                guard !Task.isCancelled else { return }
                guard generation == expectedGeneration, attentionEvaluationReady(at: now()) else { continue }
                attentionProbe = nil
                guard urgent else { return }
                evaluationTask?.cancel()
                evaluationTask = nil
                evaluationID = nil
                await evaluatePending()
                scheduleEvaluation(now: now, sleep: sleep)
                return
            }
        }
    }

    private func attentionEvaluationReady(at now: Date) -> Bool {
        !isEvaluating && !isAnsweringChat && queuedChatCount == 0
            && now.timeIntervalSince(lastCheckedAt ?? .distantPast) >= Self.urgentAssessmentSpacing
    }

    func pendingNeedsAttention() async -> Bool {
        var urgent: [OrchestrationTaskID] = []
        let selected = Set(state.settings.selectedSessions)
        let tasksByID = Dictionary(
            state.tasks.enumerated().compactMap { index, task in task.isArchived ? nil : (task.id, (index, task)) },
            uniquingKeysWith: { first, _ in first },
        )
        for id in pending {
            guard let (_, task) = tasksByID[id],
                  let identity = task.responsibleSession, selected.contains(identity),
                  let context = contexts[identity], context.identity == identity,
                  let snapshot = try? await boundedSnapshot(for: context)
            else { continue }
            guard let currentIndex = state.tasks.firstIndex(where: {
                $0.id == id && !$0.isArchived && $0.responsibleSession == identity
            }),
                snapshot.identity == identity, contexts[identity] == context,
                state.settings.selectedSessions.contains(identity)
            else { continue }
            let assessmentMissing = persistedAssessedRevision(at: currentIndex) != snapshot.revision
                || dependencyRefreshes.contains(id)
            if Self.needsAttention(
                snapshot, assessmentMissing: assessmentMissing,
                isNativeGoal: state.tasks[currentIndex].source.kind == .nativeGoal,
            ) {
                urgent.append(id)
            }
        }
        prioritizePending(urgent)
        return !urgent.isEmpty
    }

    func prioritizePending(_ urgent: [OrchestrationTaskID]) {
        guard !urgent.isEmpty else { return }
        let urgentIDs = Set(urgent)
        let front = pending.filter { urgentIDs.contains($0) }
        guard !front.isEmpty else { return }
        pending = front + pending.filter { !urgentIDs.contains($0) }
    }

    nonisolated static func asksForUser(_ snapshot: OrchestrationRuntimeSnapshot) -> Bool {
        snapshot.goalStatus == "blocked" || snapshot.status.localizedCaseInsensitiveContains("waiting")
    }

    static func needsAttention(
        _ snapshot: OrchestrationRuntimeSnapshot, assessmentMissing: Bool, isNativeGoal: Bool,
    ) -> Bool {
        let waitingNeedsAssessment = asksForUser(snapshot) && (!isNativeGoal || assessmentMissing)
        return waitingNeedsAssessment || assessmentMissing && isNativeGoal && hasCompletedNativeTurn(snapshot)
    }

    /// A completed Goal accelerates only after a newly observed, ended native turn; it never accepts it.
    static func hasCompletedNativeTurn(_ snapshot: OrchestrationRuntimeSnapshot) -> Bool {
        guard snapshot.goalStatus == "complete", snapshot.activeTurnID == nil, snapshot.turnListRead,
              (snapshot.latestCompletedTurnID ?? snapshot.lastCompletedTurnID) != nil
        else { return false }
        return true
    }
}
