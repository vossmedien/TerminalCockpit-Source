import CoreDomain
import Foundation

/// The coordination sources grouped by project once per companion pass. Each listed project used to
/// filter the whole journal, all work packages (each against all tasks), all native receipts and all
/// worker links again (1696: 111 projects, ~14 % of the main thread on every 5-s companion tick).
@MainActor
struct CockpitCompanionProjectIndex {
    struct TaskOwner: Hashable {
        let task: OrchestrationTaskID
        let owner: OrchestrationSessionIdentity
    }

    let decisions: [UUID: [OrchestrationDecision]]
    let packages: [UUID: [OrchestrationWorkPackage]]
    let ownedTasks: Set<TaskOwner>
    let records: [ProjectID: [NativeInstructionRecord]]
    let links: [UUID: [SessionID: WorkerLink]]

    init(
        state: OrchestrationState, records: some Sequence<NativeInstructionRecord> = [],
        links: [SessionID: WorkerLink] = [:],
    ) {
        decisions = Dictionary(grouping: state.journal) { $0.target.projectID.rawValue }
        packages = Dictionary(grouping: state.workPackages) { $0.owner.projectID.rawValue }
        ownedTasks = Set(state.tasks.compactMap { task in
            task.responsibleSession.map { TaskOwner(task: task.id, owner: $0) }
        })
        self.records = Dictionary(grouping: records) { $0.receipt.target.projectID }
        var byProject: [UUID: [SessionID: WorkerLink]] = [:]
        for (session, link) in links {
            guard let project = link.projectID?.rawValue else { continue }
            byProject[project, default: [:]][session] = link
        }
        self.links = byProject
    }
}
