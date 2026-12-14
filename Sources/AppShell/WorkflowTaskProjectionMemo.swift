import CoreDomain
import OrchestrationFeature

/// `WorkflowTaskProjection.make` for the main actor's loop slots, computed again only when the tasks
/// or work packages changed. Companion tick, session insight and the workflow controls each projected
/// every task on every pass (sample of build 1616: ~7 % of the main thread). An unchanged state
/// shares its arrays' storage, so the comparison is a pointer check.
@MainActor
enum WorkflowTaskProjectionMemo {
    private static var tasks: [OrchestrationTask] = []
    private static var packages: [OrchestrationWorkPackage] = []
    private static var rows: [WorkflowTaskProjection] = []

    static func make(state: OrchestrationState) -> [WorkflowTaskProjection] {
        guard tasks != state.tasks || packages != state.workPackages else {
            return rows
        }
        tasks = state.tasks
        packages = state.workPackages
        rows = WorkflowTaskProjection.make(state: state)
        return rows
    }

    /// Slot contract (TC#81): a periodic slot projects a changed state off the main actor, so the next
    /// `make` finds it ready. The rows are kept under the tasks and packages they were projected from, so
    /// `make` still projects again on the main actor when the state moved meanwhile: every reader, the
    /// acting workflow controls among them, gets exactly the current state's rows.
    static func prepare(state: OrchestrationState) async {
        guard tasks != state.tasks || packages != state.workPackages else { return }
        let stale = (tasks, packages)
        let projected = await Task.detached(priority: .utility) { WorkflowTaskProjection.make(state: state) }.value
        // A `make` for a newer state meanwhile keeps its rows.
        guard tasks == stale.0, packages == stale.1 else { return }
        (tasks, packages, rows) = (state.tasks, state.workPackages, projected)
    }
}
