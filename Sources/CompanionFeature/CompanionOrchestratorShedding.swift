import CompanionAPI
import Foundation
import os

/// What goes when dropping history does not make the record fit, least needed first; routes stay.
/// On 31.10.2026 the record outgrew its limit with all history gone and was left out whole: every
/// project's assignment ran out on the iPhone, so no project chat could send for hours. The Mac only
/// said so in its settings. A partial record says so in its `observation`.
extension CompanionOrchestratorSnapshot {
    private static let finishedPhases: Set<String> = ["integrated", "verified", "failed", "cancelled", "adopted"]

    /// One step per call; false when nothing is left to shed.
    mutating func shedDetail() -> Bool {
        dropFinishedPackages() || dropPackageDetail() || dropDiagnostics() || dropScheduleRuns()
            || dropSettledDelegations() || dropAllButRoutes()
    }

    private mutating func dropFinishedPackages() -> Bool {
        changeProjects { project in
            project.workPackages?.removeAll { Self.finishedPhases.contains($0.phase) }
        }
    }

    private mutating func dropPackageDetail() -> Bool {
        changeProjects { project in
            project.workPackages = project.workPackages?.map { package in
                var bare = package
                bare.ownedPaths = nil
                bare.evidenceReference = nil
                bare.conflicts = nil
                bare.worktree = nil
                return bare
            }
        }
    }

    private mutating func dropDiagnostics() -> Bool {
        changeProjects { $0.diagnostics = nil }
    }

    private mutating func dropScheduleRuns() -> Bool {
        func withoutRuns(_ schedules: [CompanionScheduleSnapshot]?) -> [CompanionScheduleSnapshot]? {
            schedules?.map { schedule in
                var bare = schedule
                bare.runs = nil
                return bare
            }
        }
        let before = globalSchedules
        globalSchedules = withoutRuns(before)
        let changed = changeProjects { $0.schedules = withoutRuns($0.schedules) }
        return changed || globalSchedules != before
    }

    private mutating func dropSettledDelegations() -> Bool {
        let open = delegations.filter { $0.needsApproval || $0.state == "running" }
        defer { delegations = open }
        return open.count != delegations.count
    }

    private mutating func dropAllButRoutes() -> Bool {
        let hadSchedules = globalSchedules != nil
        globalSchedules = nil
        let changed = changeProjects { project in
            project.workPackages = nil
            project.schedules = nil
        }
        return changed || hadSchedules
    }

    private mutating func changeProjects(_ change: (inout CompanionProjectCoordinationSnapshot) -> Void) -> Bool {
        guard let before = projects else { return false }
        var after = before
        for index in after.indices {
            change(&after[index])
        }
        projects = after
        return after != before
    }
}

/// Which part filled the record: byte counts only, at most every ten minutes.
enum CompanionOrchestratorSections {
    private static let log = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "companion-publish")
    private static let lastNote = OSAllocatedUnfairLock(initialState: Date.distantPast)

    static func note(_ snapshot: CompanionOrchestratorSnapshot, now: Date = Date()) {
        let isDue = lastNote.withLock { last in
            guard now.timeIntervalSince(last) >= 10 * 60 else { return false }
            last = now
            return true
        }
        guard isDue else { return }
        let projects = snapshot.projects ?? []
        let sections = [
            "tasks \(bytes(snapshot.workflowTasks))", "completions \(bytes(snapshot.completions))",
            "delegations \(bytes(snapshot.delegations))", "contacts \(bytes(projects.map(\.contacts)))",
            "packages \(bytes(projects.map(\.workPackages)))", "diagnostics \(bytes(projects.map(\.diagnostics)))",
            "schedules \(bytes(projects.map(\.schedules)))", "global \(bytes(snapshot.globalSchedules))",
            "new-session projects \(bytes(snapshot.newSessionProjects))",
        ].joined(separator: ", ")
        log.notice("orchestrator record over budget: \(sections, privacy: .public)")
    }

    private static func bytes(_ value: some Encodable) -> Int {
        (try? JSONEncoder().encode(value).count) ?? -1
    }
}
