import CoreDomain
import Foundation

/// What the Agents page's rail shows (TC#134): the orchestrator's own orders, nothing else. An order is
/// a worker the orchestrator started itself, or a worker below a session it supervises (orchestrator →
/// lead → worker, any depth). Free sessions, processes and native subagents are not orders; the old
/// "Aktive Worker" counted only native subagents and read 0 beside thirty running workers.
struct AgentsSituation: Equatable {
    struct Item: Identifiable, Equatable {
        let id: String
        /// The tile a click opens; nil when only a report in the chat is left of the worker.
        var sessionID: SessionID?
        var project: String
        var title: String
        /// Start of running work, report time of finished work.
        var date: Date?
        /// Works right now; false for a worker that rests or waits for its turn.
        var isActive = true
        var reason: String?
    }

    struct Inputs {
        var links: [SessionID: WorkerLink] = [:]
        /// Workers the orchestrator started without a session to report to, by delegation ID.
        var orchestratorWorkers: [String: OrchestratorWorker] = [:]
        /// Sessions the orchestrator supervises: selected sessions and project leads.
        var supervised: Set<SessionID> = []
        var sessions: [WorkspaceSession] = []
        var status: (SessionID) -> SessionStatus? = { _ in nil }
        var isRunning: (SessionID) -> Bool = { _ in true }
        /// Supervised sessions a quota or usage limit holds.
        var held: Set<SessionID> = []
        var chat: [OrchestrationChatMessage] = []
        var now = Date()
        var calendar = Calendar.current
    }

    var blocked: [Item] = []
    var running: [Item] = []
    var finishedToday: [Item] = []

    init() {}

    init(_ inputs: Inputs) {
        var tiles: [SessionID: WorkspaceSession] = [:]
        for session in inputs.sessions where tiles[session.id] == nil {
            tiles[session.id] = session
        }
        let scoped = Self.scopedLinks(inputs.links, supervised: inputs.supervised)
        for (worker, link) in scoped {
            if link.reported {
                appendFinished(worker, link, tile: tiles[worker], inputs: inputs)
            } else if let tile = tiles[worker] {
                appendOpen(tile, since: link.startedAt, inputs: inputs)
            }
        }
        for (delegation, record) in inputs.orchestratorWorkers where record.isStartedByOrchestrator {
            guard let raw = record.tile, let tile = tiles[SessionID(rawValue: raw)], scoped[tile.id] == nil else {
                continue
            }
            // A chat keeps its record for good; only its current work is an order that runs.
            if record.isChat == true, inputs.status(tile.id)?.isBusy != true {
                continue
            }
            appendOpen(tile, since: record.startedAt, inputs: inputs, id: delegation)
        }
        let held = inputs.held.compactMap { tiles[$0] }
        for session in held where !blocked.contains(where: { $0.sessionID == session.id }) {
            blocked.append(Item(
                id: "held-" + session.id.rawValue.uuidString, sessionID: session.id, project: session.project,
                title: session.session, reason: String(localized: "Nutzungslimit erreicht", bundle: .main),
            ))
        }
        appendChatReports(inputs)
        blocked.sort(by: Self.byProject)
        running.sort(by: Self.byProject)
        finishedToday.sort { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }

    /// Links whose parent is supervised, and links below those: a lead's worker may delegate again.
    static func scopedLinks(_ links: [SessionID: WorkerLink], supervised: Set<SessionID>) -> [SessionID: WorkerLink] {
        var scope = supervised
        var result: [SessionID: WorkerLink] = [:]
        var grew = true
        while grew {
            grew = false
            for (worker, link) in links where result[worker] == nil && scope.contains(link.parent) {
                result[worker] = link
                scope.insert(worker)
                grew = true
            }
        }
        return result
    }

    private mutating func appendOpen(
        _ tile: WorkspaceSession, since: Date?, inputs: Inputs, id: String? = nil,
    ) {
        let status = inputs.status(tile.id)
        var item = Item(
            id: id ?? tile.id.rawValue.uuidString, sessionID: tile.id, project: tile.project,
            title: tile.session, date: since, isActive: status?.isBusy ?? inputs.isRunning(tile.id),
        )
        switch status {
        case .blocked, .limited, .outOfCredit, .failed, .paused:
            item.reason = status?.title
            blocked.append(item)
        case .stopped, .scopeStopped, .done:
            // A stopped tile without a report runs nothing; the rail must not call it running.
            break
        case nil where !inputs.isRunning(tile.id):
            break
        default:
            running.append(item)
        }
    }

    private mutating func appendFinished(
        _ worker: SessionID, _ link: WorkerLink, tile: WorkspaceSession?, inputs: Inputs,
    ) {
        guard let at = link.reportedAt, inputs.calendar.isDate(at, inSameDayAs: inputs.now) else { return }
        finishedToday.append(Item(
            id: worker.rawValue.uuidString, sessionID: tile?.id,
            project: tile?.project ?? link.provider, title: tile?.session ?? link.delegationID, date: at,
            reason: link.outcome.flatMap { $0 == .success ? nil : $0.rawValue },
        ))
    }

    /// Reports of workers the orchestrator started itself: their record goes with the report, so the
    /// report in the chat is what is left of them.
    private mutating func appendChatReports(_ inputs: Inputs) {
        for message in inputs.chat where inputs.calendar.isDate(message.createdAt, inSameDayAs: inputs.now) {
            // The cheap prefix keeps the pattern match off every ordinary message of the day.
            guard message.text.hasPrefix("[Cockpit] Ergebnis der Delegation"),
                  let report = DelegationChatPresentation(message.text) else { continue }
            finishedToday.append(Item(
                id: message.id.uuidString, project: report.provider, title: report.outcome, date: message.createdAt,
            ))
        }
    }

    private static func byProject(_ lhs: Item, _ rhs: Item) -> Bool {
        if lhs.project != rhs.project {
            return lhs.project.localizedStandardCompare(rhs.project) == .orderedAscending
        }
        return (lhs.date ?? .distantPast) < (rhs.date ?? .distantPast)
    }
}
