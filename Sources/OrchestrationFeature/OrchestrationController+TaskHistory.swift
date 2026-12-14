import CoreDomain
import Foundation
import PersistenceAPI

/// Finished history of closed tiles leaves the orchestration document for the task history store
/// (26.10.2026: the document hit its ceiling with 658 live tasks of closed tiles and 256 archive
/// entries). Order: copy, read back and compare, back up the stored document, then remove and save.
/// A failed step leaves the task in the document; a task copied twice is the same row. Reopening a
/// session brings its tasks back, so the move is reversible like the orphan archive.
public extension OrchestrationController {
    static let taskHistoryInterval: TimeInterval = 10 * 60

    /// At most every `taskHistoryInterval`; `force` for the measurement and tests. Returns how many
    /// tasks left the document.
    @discardableResult
    func moveClosedTileHistory(present: Set<SessionID>, now: Date = Date(), force: Bool = false) async -> Int {
        await bootstrap()
        guard didLoad, let store = taskHistory,
              force || now.timeIntervalSince(lastTaskHistoryPass) >= Self.taskHistoryInterval else { return 0 }
        lastTaskHistoryPass = now
        return await serializedTaskHistory { await self.park(present: present, store: store, now: now) }
    }

    /// Sessions open again take their parked tasks back before they are assigned or listed. The
    /// parked sessions are read inside the serialized step, after a move in flight has finished.
    func restoreParkedTasks(present: Set<SessionID>) async {
        guard let store = taskHistory, !parkedSessions.isDisjoint(with: present) else { return }
        _ = await serializedTaskHistory {
            let sessions = self.parkedSessions.intersection(present)
            guard !sessions.isEmpty,
                  await self.restoreParked(store: store, read: { try await store.parkedTasks(sessions: sessions) })
            else { return 0 }
            self.parkedSessions.subtract(sessions)
            return 0
        }
    }
}

extension OrchestrationController {
    var taskHistory: (any OrchestrationTaskHistoryPersistence)? {
        persistence as? any OrchestrationTaskHistoryPersistence
    }

    func loadParkedSessions() async {
        guard let store = taskHistory else { return }
        do {
            parkedSessions = try await store.parkedSessionIDs()
        } catch {
            OrchestrationLog.logger.error("task history unreadable; nothing moves this run")
            lastTaskHistoryPass = .distantFuture
        }
    }

    /// Parked orphans for an explicit unarchive, restored into the document first.
    func restoreParkedOrphans(_ ids: Set<OrchestrationTaskID>?, projectID: ProjectID?) async {
        guard let store = taskHistory else { return }
        _ = await serializedTaskHistory {
            _ = await self.restoreParked(store: store, read: {
                try await store.parkedTasks(ids: ids, projectID: projectID).filter { $0.orphanArchive != nil }
            })
            return 0
        }
    }

    private func park(
        present: Set<SessionID>, store: any OrchestrationTaskHistoryPersistence, now: Date,
    ) async -> Int {
        // A task the user explicitly restored stays, like the orphan pass leaves it.
        let candidates = state.closedTileHistory(present: present).filter { !wasRestoredByUser($0) }
        guard !candidates.isEmpty else { return 0 }
        do {
            try await store.parkTasks(candidates, at: now)
        } catch {
            OrchestrationLog.logger.error("task history copy failed; tasks stay in the document")
            return 0
        }
        // Only tasks unchanged since the copy and still parkable leave the document.
        let copied = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let parkable = Set(state.closedTileHistory(present: present).filter { !wasRestoredByUser($0) }.map(\.id))
        let leaving = Set(state.tasks.filter { parkable.contains($0.id) && copied[$0.id] == $0 }.map(\.id))
        guard !leaving.isEmpty else { return 0 }
        let (previous, previousParked) = (state, parkedSessions)
        state.tasks.removeAll { leaving.contains($0.id) }
        leaving.forEach { snapshots[$0] = nil; dependencyRefreshes.remove($0) }
        pending.removeAll { leaving.contains($0) }
        // Marked before the save: a session registering meanwhile gets no new empty assignment.
        parkedSessions.formUnion(candidates.filter { leaving.contains($0.id) }.compactMap(\.owningSession?.sessionID))
        generation += 1
        do {
            try await persist()
        } catch {
            restoreAfterFailedSave(previous)
            parkedSessions = previousParked
            fail(error)
            return 0
        }
        OrchestrationLog.logger.notice("task history: \(leaving.count, privacy: .public) tasks left the document")
        return leaving.count
    }

    /// True once the read tasks are in the document. A row goes only after the save and only for an open
    /// task the stored document keeps. Archived tasks keep their row: the store prunes old finished
    /// archives beyond its count, also later, so the row is their durable copy (a later move replaces
    /// it, a known task is never added twice). An open task whose session got another open one
    /// meanwhile returns archived, so no session holds two assignments.
    private func restoreParked(
        store: any OrchestrationTaskHistoryPersistence, read: () async throws -> [OrchestrationTask],
    ) async -> Bool {
        let parked: [OrchestrationTask]
        do { parked = try await read() } catch { return false }
        let known = Set(state.tasks.map(\.id))
        var openSessions = Set(state.tasks.filter { !$0.isArchived && $0.workflow == nil }
            .compactMap(\.owningSession?.sessionID))
        let returning = parked.filter { !known.contains($0.id) }.map { task in
            var task = task
            if !task.isArchived, let session = task.owningSession?.sessionID, !openSessions.insert(session).inserted {
                task.archivedAt = Date()
            }
            return task
        }
        if !returning.isEmpty {
            let previous = state
            state.tasks += returning
            generation += 1
            do { try await persist() } catch {
                restoreAfterFailedSave(previous)
                fail(error)
                return false
            }
        }
        let stored = Set(state.prunedArchivedTasks().tasks.filter { !$0.isArchived }.map(\.id))
        try? await store.removeParkedTasks(Set(parked.map(\.id)).intersection(stored))
        return true
    }

    /// Moves and restores never interleave: a restore waits for a move in flight and vice versa.
    private func serializedTaskHistory(_ body: @escaping @MainActor () async -> Int) async -> Int {
        let previous = taskHistoryMove
        let task = Task { @MainActor in
            await previous?.value
            return await body()
        }
        taskHistoryMove = Task { _ = await task.value }
        return await task.value
    }
}
