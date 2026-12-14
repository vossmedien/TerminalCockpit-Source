import Foundation

/// TC#132: on 20.11.2026 the document held 256 packages, the ceiling, and every new plan was refused.
/// Settled packages (verified or cancelled, no active execution) leave the live list for a bounded archive
/// unless something live still names them: a live package's dependency, a journal commitment or a live
/// workflow task. Runs in `bounded()`, so on every load and save before the ceiling is checked, and through
/// `persist()` on the live state too; callers take package indices before `persist()`, never across it.
/// Archived packages are history: a later change of the parent's instruction no longer reopens them.
/// TC#327: on 06.12.2026 open leftovers (planned, waiting, working; up to two months old) filled the ceiling
/// and blocked every project. An open package untouched for `orphanedWorkPackageAge` that no session runs and
/// nothing live still needs is cancelled with its reason and archived, on every load and save. Its age counts
/// from the newest live package change, not the wall clock, so `bounded()` stays a function of the document:
/// a stored state loads unchanged and a projection (project move) still equals its bounded form.
public extension OrchestrationState {
    static let maximumWorkPackages = 256
    /// Archiving starts above this count and runs in one batch down to `retainedLiveWorkPackages`, so the
    /// archive is trimmed (and encoded for its byte bound) once per batch, not on every new plan.
    static let archivingThreshold = 192
    static let retainedLiveWorkPackages = 160
    /// Beyond either bound only the oldest archived packages fall out.
    static let retainedArchivedWorkPackages = 1024
    static let archivedWorkPackageByteBudget = 2 * 1024 * 1024
    static let orphanedWorkPackageAge: TimeInterval = 7 * 24 * 60 * 60

    /// Whether one more package fits once the settled and the orphaned ones are archived.
    var admitsNewWorkPackage: Bool {
        archivingSettledWorkPackages().workPackages.count < Self.maximumWorkPackages
    }

    func archivingSettledWorkPackages() -> OrchestrationState {
        var copy = self
        copy.archiveSettledWorkPackagesInPlace()
        return copy
    }
}

extension OrchestrationState {
    mutating func archiveSettledWorkPackagesInPlace() {
        guard !workPackages.isEmpty || archivedWorkPackages != nil else { return }
        var live = workPackages
        let liveIDs = Set(live.map(\.id))
        let existingArchive = archivedWorkPackages ?? []
        var archive = existingArchive.filter { !liveIDs.contains($0.id) }
        let archiveFiltered = archive.count != existingArchive.count
        let committed = Set(journal.compactMap { $0.independentWork?.workPackageID })
        let restoredCount = restore(into: &live, from: &archive, committed: committed)
        let workflowTasks = Set(tasks.filter { !$0.isArchived && $0.workflow != nil }.map(\.id))
        let latest = live.map(\.updatedAt).max() ?? .distantPast
        let orphans = Self.orphans(in: live, before: latest.addingTimeInterval(-Self.orphanedWorkPackageAge)) {
            !committed.contains($0.id) && !workflowTasks.contains($0.parentTaskID)
        }
        var removed = orphans
        if live.count - removed.count > Self.archivingThreshold {
            removed.formUnion(Self.settledToArchive(
                in: live, excluding: removed, committed: committed, workflowTasks: workflowTasks,
            ))
        }
        guard archiveFiltered || restoredCount > 0 || !removed.isEmpty else { return }
        if !removed.isEmpty {
            archive = Self.trimmed(archive + live.filter { removed.contains($0.id) }.map {
                orphans.contains($0.id) ? $0.cancelledAsOrphan(at: latest) : $0
            })
        }
        workPackages = removed.isEmpty ? live : live.filter { !removed.contains($0.id) }
        archivedWorkPackages = archive.isEmpty && archivedWorkPackages == nil ? nil : archive
    }

    private static func settledToArchive(
        in live: [OrchestrationWorkPackage],
        excluding initiallyRemoved: Set<OrchestrationWorkPackageID>,
        committed: Set<OrchestrationWorkPackageID>,
        workflowTasks: Set<OrchestrationTaskID>,
    ) -> Set<OrchestrationWorkPackageID> {
        var removed = initiallyRemoved
        let candidates = live.filter {
            $0.isSettled && !committed.contains($0.id) && !workflowTasks.contains($0.parentTaskID)
        }.sorted(by: Self.isOlder)
        while live.count - removed.count > Self.retainedLiveWorkPackages,
              let next = candidates.first(where: { candidate in
                  !removed.contains(candidate.id) && !live.contains {
                      !removed.contains($0.id) && $0.dependencies.contains(candidate.id)
                  }
              }) {
            removed.insert(next.id)
        }
        return removed
    }

    /// A live dependency or a journal commitment brings an archived package back, with its predecessors.
    private func restore(
        into live: inout [OrchestrationWorkPackage], from archive: inout [OrchestrationWorkPackage],
        committed: Set<OrchestrationWorkPackageID>,
    ) -> Int {
        guard !archive.isEmpty else { return 0 }
        let parents = Set(tasks.map(\.id))
        var liveIDs = Set(live.map(\.id))
        var missing = live.flatMap(\.dependencies) + committed
        var restoredCount = 0
        while let id = missing.popLast() {
            guard !liveIDs.contains(id),
                  let index = archive.firstIndex(where: { $0.id == id && parents.contains($0.parentTaskID) })
            else { continue }
            var restored = archive.remove(at: index)
            restored.followParent(in: tasks)
            live.append(restored)
            liveIDs.insert(restored.id)
            restoredCount += 1
            missing += restored.dependencies
        }
        return restoredCount
    }

    /// Open packages untouched since `cutoff` without a session, kept together with every live package that
    /// still depends on them and every one that still waits on a kept open package.
    private static func orphans(
        in live: [OrchestrationWorkPackage], before cutoff: Date,
        unbound: (OrchestrationWorkPackage) -> Bool,
    ) -> Set<OrchestrationWorkPackageID> {
        var orphans = Set(live.filter { $0.isOrphaned(before: cutoff) && unbound($0) }.map(\.id))
        while true {
            let kept = live.filter { !orphans.contains($0.id) }
            let needed = Set(kept.flatMap(\.dependencies))
            let awaited = Set(kept.filter { !$0.isSettled }.map(\.id))
            let pinned = live.filter {
                orphans.contains($0.id) && (needed.contains($0.id) || $0.dependencies.contains(where: awaited.contains))
            }
            guard !pinned.isEmpty else { return orphans }
            orphans.subtract(pinned.map(\.id))
        }
    }

    private static func isOlder(_ lhs: OrchestrationWorkPackage, _ rhs: OrchestrationWorkPackage) -> Bool {
        (lhs.updatedAt, lhs.id.rawValue.uuidString) < (rhs.updatedAt, rhs.id.rawValue.uuidString)
    }

    /// Newest first within the count and byte bounds; the archive keeps its order.
    private static func trimmed(_ archive: [OrchestrationWorkPackage]) -> [OrchestrationWorkPackage] {
        let encoder = JSONEncoder()
        var used = 0
        var kept = Set<OrchestrationWorkPackageID>()
        for package in archive.sorted(by: isOlder).reversed() where kept.count < retainedArchivedWorkPackages {
            used += (try? encoder.encode(package).count) ?? archivedWorkPackageByteBudget
            guard used <= archivedWorkPackageByteBudget else { break }
            kept.insert(package.id)
        }
        return archive.filter { kept.contains($0.id) }
    }
}

private extension OrchestrationWorkPackage {
    var isSettled: Bool {
        [.verified, .cancelled].contains(status) && activeExecutionThreadID == nil
    }

    /// Open, unchanged since `cutoff`, and no session ran or reported on it since then.
    func isOrphaned(before cutoff: Date) -> Bool {
        [.planned, .waiting, .working].contains(status) && activeExecutionThreadID == nil && updatedAt < cutoff
            && executions.allSatisfy { ($0.observedAt ?? $0.linkedAt) < cutoff }
    }

    /// Cancelled, not deleted: the reason names the former status and keeps the former reason.
    func cancelledAsOrphan(at now: Date) -> OrchestrationWorkPackage {
        var copy = self
        let days = Int(OrchestrationState.orphanedWorkPackageAge / (24 * 60 * 60))
        let reason = "Automatisch beendet: \(status.rawValue) seit über \(days) Tagen verwaist, ohne Session, "
            + "Abhängige oder Zusage (TC#327)." + (statusReason.map { " Vorher: \($0)" } ?? "")
        copy.statusReason = String(reason.prefix(2000))
        copy.status = .cancelled
        copy.revision = revision < Int.max ? revision + 1 : revision
        copy.updatedAt = now
        return copy
    }

    /// What a reassignment did to live packages while this one was archived (runtime switch, project move).
    mutating func followParent(in tasks: [OrchestrationTask]) {
        guard kind != .review,
              let current = tasks.first(where: { $0.id == parentTaskID && !$0.isArchived })?.responsibleSession,
              current != owner else { return }
        if current.accountID != owner.accountID || current.projectID != owner.projectID
            || current.threadID != owner.threadID {
            executions = []
            activeExecutionThreadID = nil
        }
        owner = current
    }
}
