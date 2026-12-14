import Foundation

/// Finished history must not grow the single persisted orchestration document without bound: on
/// 16.10.2026 it reached its 4 MiB ceiling and every later save failed; on 26.10.2026 again, now
/// mostly through live tasks of closed tiles and restorable orphan archives (ceiling raised to 8 MiB). Ceiling: a fixed
/// count of
/// archived tasks and a byte budget for resolved journal text; a separate history table is the
/// upgrade path if longer retention is ever needed. Open work, packages and unresolved deliveries
/// are never dropped.
public extension OrchestrationState {
    static let retainedArchivedTasks = 32
    /// Reversibly archived orphans stay restorable up to this count, newest first; older ones
    /// compact like other finished history (ceiling; a history table is the upgrade path).
    static let retainedOrphanArchivedTasks = 512
    static let resolvedJournalByteBudget = 256 * 1024

    func compactingHistory() -> OrchestrationState {
        var copy = self
        copy.compactHistoryInPlace()
        return copy
    }

    /// Applied only where the document is stored or loaded, never to a live controller state, so
    /// task indices held across a save stay valid.
    func prunedArchivedTasks() -> OrchestrationState {
        var copy = self
        copy.tasks = retainedTasks()
        return copy
    }

    /// Unresolved entries are kept by the caller; resolved ones are kept newest first while they fit.
    func journalWithinResolvedByteBudget(_ budget: Int = Self.resolvedJournalByteBudget) -> [OrchestrationDecision] {
        let encoder = JSONEncoder()
        var used = 0
        var dropped = Set<UUID>()
        for decision in journal.filter(\.isResolvedForRetention).sorted(by: Self.isNewerDecision) {
            let size = (try? encoder.encode(decision).count) ?? budget
            if used + size > budget {
                dropped.insert(decision.actionID)
            } else {
                used += size
            }
        }
        return journal.filter { !dropped.contains($0.actionID) }
    }

    private func retainedTasks() -> [OrchestrationTask] {
        var referenced = Set(workPackages.map(\.parentTaskID))
        referenced.formUnion(journal.filter { !$0.isResolvedForRetention }.map(\.taskID))
        for task in tasks where !task.isArchived {
            referenced.formUnion(task.snapshot.dependencies)
        }
        let newestFirst = { (lhs: OrchestrationTask, rhs: OrchestrationTask) in
            (lhs.archivedAt ?? .distantPast) > (rhs.archivedAt ?? .distantPast)
        }
        let removable = tasks
            .filter { $0.isArchived && $0.workflow == nil && $0.orphanArchive == nil && !referenced.contains($0.id) }
            .sorted(by: newestFirst).dropFirst(Self.retainedArchivedTasks)
        let orphans = tasks
            .filter { $0.isArchived && $0.workflow == nil && $0.orphanArchive != nil && !referenced.contains($0.id) }
            .sorted(by: newestFirst).dropFirst(Self.retainedOrphanArchivedTasks)
        let removed = Set((removable + orphans).map(\.id))
        return tasks.filter { !removed.contains($0.id) }
    }

    private static func isNewerDecision(_ lhs: OrchestrationDecision, _ rhs: OrchestrationDecision) -> Bool {
        lhs.updatedAt == rhs.updatedAt
            ? lhs.actionID.uuidString > rhs.actionID.uuidString : lhs.updatedAt > rhs.updatedAt
    }
}

public extension OrchestrationSessionIdentity {
    /// Account, tile and thread; the runtime identifier changes with every process start.
    func isSameSession(as other: OrchestrationSessionIdentity) -> Bool {
        accountID == other.accountID && sessionID == other.sessionID && threadID == other.threadID
    }
}

public extension OrchestrationTask {
    /// One entry per session, the latest runtime last: a restart is no newly involved session.
    var withDistinctInvolvedSessions: OrchestrationTask {
        guard involvedSessions.count > 1 else { return self }
        var seen = Set<SessionIdentityKey>()
        seen.reserveCapacity(involvedSessions.count)
        var reversedDistinct: [OrchestrationSessionIdentity] = []
        reversedDistinct.reserveCapacity(involvedSessions.count)
        for identity in involvedSessions.reversed() where seen.insert(SessionIdentityKey(identity)).inserted {
            reversedDistinct.append(identity)
        }
        guard reversedDistinct.count < involvedSessions.count else { return self }
        var copy = self
        copy.involvedSessions = reversedDistinct.reversed()
        return copy
    }
}

extension OrchestrationState {
    mutating func compactHistoryInPlace() {
        for index in tasks.indices where tasks[index].hasDuplicateInvolvedSessions {
            tasks[index] = tasks[index].withDistinctInvolvedSessions
        }
    }
}

private struct SessionIdentityKey: Hashable {
    let accountID: AccountID
    let sessionID: SessionID
    let threadID: String?

    init(_ identity: OrchestrationSessionIdentity) {
        accountID = identity.accountID
        sessionID = identity.sessionID
        threadID = identity.threadID
    }
}

private extension OrchestrationTask {
    var hasDuplicateInvolvedSessions: Bool {
        guard involvedSessions.count > 1 else { return false }
        var seen = Set<SessionIdentityKey>()
        seen.reserveCapacity(involvedSessions.count)
        for identity in involvedSessions where !seen.insert(SessionIdentityKey(identity)).inserted {
            return true
        }
        return false
    }
}
