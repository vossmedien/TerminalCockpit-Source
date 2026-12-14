import BoardFeature
import CoreDomain
import Foundation
import OrchestrationFeature

/// TC#227: what each delegated worker tile is named from (`WorkerTileTitle`), read from memory only: the worker's
/// link (goal, contract, how it ended), the ticket its delegation reserved (`CockpitBoardLeadBindings`) and the
/// board listing the slot already read (`CockpitBoardOverviewSource`: issue title, column, binding). The name
/// is stored as the tile's name through `applyObservedTitles`, so sidebar, tile header, web, iPhone and
/// `cockpit_sessions` all show the same title. Leads keep their names; a name the user gave keeps its name.
@MainActor
enum CockpitWorkerTileTitles {
    /// The inputs of the last pass: the board slot renames again only when one of them changed.
    static var lastInputs: [SessionID: WorkerTileTitle.Input] = [:]
}

extension CockpitRootView {
    /// One input per worker tile: linked workers and tiles a board item is bound to, never a project lead.
    func workerTileTitleInputs(only tile: SessionID? = nil) -> [SessionID: WorkerTileTitle.Input] {
        let links = CockpitWorkerLinks.shared.links
        let board = CockpitBoardOverviewSource.shared
        let entries = board.entries.map(\.item)
        var boundItems: [SessionID: BoardItem] = [:]
        for item in entries {
            if let id = item.binding.flatMap({ UUID(uuidString: $0.sessionID) }).map(SessionID.init(rawValue:)) {
                boundItems[id] = item
            }
        }
        let reserved = CockpitBoardLeadBindings.shared.book.entries
        let leads = Set((orchestration?.state.settings.projectLeads ?? []).map(\.sessionID))
        var inputs: [SessionID: WorkerTileTitle.Input] = [:]
        for session in workspaceSessions where tile == nil || session.id == tile {
            let link = links[session.id]
            guard link != nil || boundItems[session.id] != nil, !leads.contains(session.id) else { continue }
            let reference = boundItems[session.id]?.reference
                ?? link.flatMap { link in reserved.last { $0.delegationID == link.delegationID }?.reference }
            // A ticket's title and column come from the board: before its first read, keep the name.
            guard reference == nil || board.fetchedAt != nil else { continue }
            let item = boundItems[session.id] ?? reference.flatMap { reference in
                entries.first { BoardLeadReservations.same($0.reference, reference) }
            }
            let goal = link?.handoff?.goal.flatMap(WorkerTileTitle.statedGoal)
            let sources = [item?.title, goal, link?.contract?.acceptanceCriteria.first].compactMap(\.self)
                .filter { !SessionDisplayName.isPlaceholder($0, for: session) }
            let replaced = link.map { link in
                item?.binding.map { $0.delegationID != link.delegationID } ?? false
            } ?? false
            inputs[session.id] = WorkerTileTitle.Input(
                mark: WorkerTileStatus.mark(column: item?.column, outcome: link?.outcome, replaced: replaced),
                ticket: reference?.number, sources: sources,
            )
        }
        return inputs
    }

    /// Run by the board slot: renames worker tiles once a bound ticket's column, a worker's end or its ticket
    /// changed since the last pass. No board or delegation read of its own.
    func refreshWorkerTileTitlesIfChanged() async {
        guard isPrimaryWindow else { return }
        let inputs = workerTileTitleInputs()
        guard inputs != CockpitWorkerTileTitles.lastInputs else { return }
        CockpitWorkerTileTitles.lastInputs = inputs
        await refreshWorkspaceSessionTitles()
    }

    /// A delegated worker is named from ticket and result (TC#227), else a role names a new worker, else its goal or
    /// task, so no start path leaves "Claude · Opus 5.5" on it.
    func titleWorker(_ tile: SessionID, for action: OrchestratorAction) {
        let input = workerTileTitleInputs(only: tile)[tile]
        guard let session = workspaceSessions.first(where: { $0.id == tile }),
              let title = input.flatMap({ WorkerTileTitle.title($0, project: session.project) })
              ?? normalizedWorkerGoal(action.role)
              ?? [action.goal, action.task, action.workDraft?.taskInstruction].lazy.compactMap({
                  SessionDisplayName.suggestedTitle(for: session, task: $0)
              }).first,
              session.session != title else { return }
        replaceWorkspaceSession(session.renamed(to: title))
        Task { await persistSessionsAndTiles() }
    }
}
