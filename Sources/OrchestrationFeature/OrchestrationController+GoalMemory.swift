import CoreDomain
import Foundation

/// A live native turn that is currently waiting for the user.
public struct OrchestrationNativeQuestionOccurrence: Equatable, Sendable {
    public let identity: OrchestrationSessionIdentity
    public let turnID: String
    public let occurrenceID: String
    public let status: String

    public init(identity: OrchestrationSessionIdentity, turnID: String, occurrenceID: String, status: String) {
        self.identity = identity
        self.turnID = turnID
        self.occurrenceID = occurrenceID
        self.status = status
    }
}

/// A fresh native read separates a thread that is merely open from a turn that is still running.
/// Project leads keep their thread and Goal alive between delegations, so `status == active` alone
/// is not an activity receipt.
public struct OrchestrationNativeThreadActivity: Equatable, Sendable {
    public let status: String
    public let activeTurnID: String?
    public let turnListRead: Bool
    public let backgroundWork: SessionBackgroundWork?

    public init(
        status: String, activeTurnID: String?, turnListRead: Bool = false,
        backgroundWork: SessionBackgroundWork? = nil,
    ) {
        self.status = status
        self.activeTurnID = activeTurnID
        self.turnListRead = turnListRead
        self.backgroundWork = backgroundWork
    }
}

public extension OrchestrationController {
    /// Native waiting turns from the latest live read only. A historical assessment never becomes
    /// a persistent question identity after its thread has advanced.
    var nativeQuestionOccurrences: [SessionID: OrchestrationNativeQuestionOccurrence] {
        var result: [SessionID: OrchestrationNativeQuestionOccurrence] = [:]
        let selected = Set(state.settings.selectedSessions)
        for task in state.tasks where !task.isArchived {
            guard let identity = task.responsibleSession,
                  selected.contains(identity),
                  let snapshot = liveSnapshots[identity.sessionID],
                  snapshot.identity == identity,
                  ["waitingOnApproval", "waitingOnUserInput"].contains(snapshot.status),
                  let turnID = snapshot.activeTurnID, !turnID.isEmpty,
                  let occurrenceID = snapshot.questionOccurrenceID, !occurrenceID.isEmpty
            else { continue }
            result[identity.sessionID] = .init(
                identity: identity, turnID: turnID, occurrenceID: occurrenceID, status: snapshot.status,
            )
        }
        return result
    }

    /// Bound for one session's goal read before app termination. The whole preparation has 15 s
    /// and the OpenCode interrupt after it needs most of them (k3-termination-1956).
    nonisolated static let terminationGoalReadLimit: Duration = .seconds(2)

    /// Sessions whose connected native goal is currently active. Used before app termination,
    /// because stopping the app-servers pauses these goals.
    func activeNativeGoalSessionIDs(
        readLimit: Duration = OrchestrationController.terminationGoalReadLimit,
    ) async -> Set<SessionID> {
        // A live read can fail, hang or be skipped as already overdue while a connection is being
        // rebuilt; then the last known status counts, otherwise every goal of that session would stay
        // paused after the restart. The reads run side by side, so the step ends near `readLimit`.
        let known = nativeGoalStatuses
        // All reads start before the first is awaited; a task group's main-actor children trip the
        // region-based isolation checker of the current toolchain.
        let reads = contexts.map { identity, context in
            (identity.sessionID, Task { try? await self.boundedSnapshot(for: context, limit: readLimit) })
        }
        return await withTaskCancellationHandler {
            var result = Set<SessionID>()
            for (sessionID, read) in reads {
                let status = await read.value.map(\.goalStatus) ?? known[sessionID]
                if status == "active" {
                    result.insert(sessionID)
                }
            }
            return result
        } onCancel: {
            reads.forEach { $0.1.cancel() }
        }
    }
}

public extension OrchestrationController {
    /// Whether the account's configured reserve still allows resuming native goal work.
    func quotaPermitsGoalResume(accountID: AccountID, requiresAvailableQuota: Bool = false) async -> Bool {
        guard requiresAvailableQuota else { return await quotaAllows(accountID) }
        guard let reserve = state.settings.accountReserves?.first(where: { $0.accountID == accountID }),
              let quotaReader else { return false }
        let expected = generation
        let status = await quotaReader.quotaStatus(accountID: accountID, force: true)
        guard !Task.isCancelled, generation == expected,
              state.settings.accountReserves?.contains(reserve) == true else { return false }
        quotaStatuses[accountID] = status
        return availableQuotaPermitsGoalResume(accountID: accountID)
    }

    /// Usage-limit recovery requires fresh usable capacity under the existing reserve.
    /// Native credits are a separate capacity source; they do not reset the included window.
    func availableQuotaPermitsGoalResume(accountID: AccountID) -> Bool {
        guard quotaReader != nil,
              let reserve = state.settings.accountReserves?.first(where: { $0.accountID == accountID }),
              case let .available(snapshot)? = quotaStatuses[accountID] else { return false }
        return snapshot.spendControlReached != true && snapshot.permits(reserve)
    }

    /// Restores the active state of a goal that was active when the app stopped its server.
    /// An already active goal counts as restored; reactivation itself respects the reserve.
    func reactivateNativeGoal(sessionID: SessionID) async -> Bool {
        let expected = generation
        guard workAllowed(), !Task.isCancelled, let context = currentContext(forSession: sessionID),
              state.settings.selectedSessions.contains(context.identity)
        else { return false }
        if await (try? runtime.snapshot(for: context))?.goalStatus == "active" {
            return true
        }
        guard await quotaAllows(context.identity.accountID), workAllowed(), generation == expected,
              !Task.isCancelled else { return false }
        return await (try? runtime.reactivatePausedGoal(for: context)) == true
    }
}

public extension OrchestrationController {
    /// Native thread status ("active", "idle", "waitingOnUserInput", …) per supervised session.
    var nativeThreadStatuses: [SessionID: String] {
        var result: [SessionID: String] = [:]
        for task in state.tasks where !task.isArchived {
            guard let sessionID = task.responsibleSession?.sessionID,
                  let status = latestSnapshot(task: task.id, session: sessionID)?.status else { continue }
            result[sessionID] = status
        }
        return result
    }

    /// A display read must still belong to this task's exact account/project/thread binding.
    /// Callers choose their existing observation window; stale state cannot prove an idle turn.
    func nativeThreadStatuses(observedAfter cutoff: Date) -> [SessionID: String] {
        nativeThreadActivities(observedAfter: cutoff).mapValues(\.status)
    }

    /// Fresh native thread activity per supervised session. A non-nil `activeTurnID` is the
    /// authoritative signal for foreground work; a durable active Goal is not.
    func nativeThreadActivities(observedAfter cutoff: Date) -> [SessionID: OrchestrationNativeThreadActivity] {
        var result: [SessionID: OrchestrationNativeThreadActivity] = [:]
        for task in state.tasks where !task.isArchived {
            guard let identity = task.responsibleSession,
                  let snapshot = latestSnapshot(task: task.id, session: identity.sessionID),
                  snapshot.identity == identity, snapshot.capturedAt >= cutoff else { continue }
            result[identity.sessionID] = .init(
                status: snapshot.status, activeTurnID: snapshot.activeTurnID, turnListRead: snapshot.turnListRead,
                backgroundWork: snapshot.backgroundWork,
            )
        }
        return result
    }

    /// The newest message of each supervised session, as context for questions to the user.
    var nativeLastMessages: [SessionID: String] {
        var result: [SessionID: String] = [:]
        for task in state.tasks where !task.isArchived {
            guard let sessionID = task.responsibleSession?.sessionID,
                  let message = latestSnapshot(task: task.id, session: sessionID)?.recentMessages
                  .reversed().lazy.compactMap(Self.agentText).first
            else { continue }
            result[sessionID] = String(message.prefix(600))
        }
        return result
    }

    /// Native goal status per supervised session from the latest runtime snapshots.
    var nativeGoalStatuses: [SessionID: String] {
        var result: [SessionID: String] = [:]
        for task in state.tasks where !task.isArchived {
            guard let sessionID = task.responsibleSession?.sessionID,
                  let status = latestSnapshot(task: task.id, session: sessionID)?.goalStatus else { continue }
            result[sessionID] = status
        }
        return result
    }

    /// The user's explicit request to continue a paused or usage-limited goal.
    func resumeNativeGoal(sessionID: SessionID) async {
        let expected = generation
        guard workAllowed(), !Task.isCancelled else { return }
        guard let context = currentContext(forSession: sessionID) else {
            notice = String(localized: "Die Session ist nicht mit der Orchestrierung verbunden.", bundle: .main)
            return
        }
        do {
            guard await quotaAllows(context.identity.accountID) else { throw OrchestrationError.quotaRestricted }
            guard workAllowed(), generation == expected, !Task.isCancelled else { return }
            _ = try await runtime.reactivatePausedGoal(for: context, origin: .user, authorize: {})
            if let task = state.tasks.first(where: { $0.responsibleSession?.sessionID == sessionID }) {
                _ = await refresh([task.id], generation: generation)
            }
        } catch {
            notice = error.localizedDescription
        }
    }
}

public extension OrchestrationController {
    /// Snapshot lines start with who spoke; the session's own agent is Codex or Claude.
    nonisolated static let agentPrefixes = ["Codex: ", "Claude: "]

    /// The text of a line the session's agent wrote, without its speaker.
    nonisolated static func agentText(_ line: String) -> String? {
        agentPrefixes.first(where: line.hasPrefix).map { String(line.dropFirst($0.count)) }
    }
}
