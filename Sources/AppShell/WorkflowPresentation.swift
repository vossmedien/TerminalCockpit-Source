import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ReleaseChannelFeature
import SwiftUI

extension WorkflowTaskPhase {
    var title: String {
        switch self {
        case .open: String(localized: "Offen", bundle: .main)
        case .working: String(localized: "In Arbeit", bundle: .main)
        case .waiting: String(localized: "Wartet", bundle: .main)
        case .decision: String(localized: "Entscheidung", bundle: .main)
        case .acceptance: String(localized: "Abnahme offen", bundle: .main)
        case .accepted: String(localized: "Abgenommen", bundle: .main)
        case .archived: String(localized: "Archiviert", bundle: .main)
        }
    }

    var symbol: String {
        switch self {
        case .open: "circle"
        case .working: "play.circle"
        case .waiting: "pause.circle"
        case .decision: "questionmark.circle"
        case .acceptance: "checkmark.magnifyingglass"
        case .accepted: "checkmark.circle.fill"
        case .archived: "archivebox"
        }
    }

    var color: Color {
        switch self {
        case .accepted: .green
        case .waiting, .decision: .orange
        case .working: .accentColor
        default: .secondary
        }
    }
}

extension WorkflowCriterionStatus {
    var title: String {
        switch self {
        case .open: String(localized: "Offen", bundle: .main)
        case .passed: String(localized: "Bestanden", bundle: .main)
        case .failed: String(localized: "Fehlgeschlagen", bundle: .main)
        case .unavailable: String(localized: "Nicht prüfbar", bundle: .main)
        }
    }

    var symbol: String {
        switch self {
        case .open: "circle"
        case .passed: "checkmark.circle.fill"
        case .failed: "xmark.circle.fill"
        case .unavailable: "minus.circle"
        }
    }

    var color: Color {
        switch self {
        case .passed: .green
        case .failed: .red
        case .unavailable: .orange
        case .open: .secondary
        }
    }
}

extension WorkflowRiskClass {
    var title: String {
        switch self {
        case .throwaway: String(localized: "Wegwerfwerkzeug", bundle: .main)
        case .internalTool: String(localized: "Internes Werkzeug", bundle: .main)
        case .productive: String(localized: "Produktiv", bundle: .main)
        }
    }

    var guidance: String {
        switch self {
        case .throwaway:
            String(localized: "Ausfall, Neubau und Abhängigkeiten sind gering; keine Pflichtstufen.", bundle: .main)
        case .internalTool:
            String(localized: "Wird im Team genutzt; fokussierte Checks statt voller Produktabnahme.", bundle: .main)
        case .productive:
            String(localized: "Echte Nutzer oder Daten; unabhängiger Review ist Pflicht.", bundle: .main)
        }
    }
}

extension WorkflowStage {
    var title: String {
        switch self {
        case .briefing: String(localized: "Briefing & Vertrag", bundle: .main)
        case .documentation: String(localized: "Dokumentation / Context7", bundle: .main)
        case .implementation: String(localized: "Umsetzung", bundle: .main)
        case .visibleTest: String(localized: "Sichtbare Prüfung", bundle: .main)
        case .focusedCheck: String(localized: "Fokussierte Checks", bundle: .main)
        case .codeReview: String(localized: "Code-Review", bundle: .main)
        case .security: String(localized: "Sicherheitsprüfung", bundle: .main)
        case .delivery: String(localized: "Lieferung", bundle: .main)
        }
    }
}

struct WorkflowPortfolioContext {
    let projects: [PersistedProject]
    let sessions: [WorkspaceSession]
    /// Sessions with a visible tile or a running process; nil when unknown (nothing counts as orphaned).
    var present: Set<SessionID>?
    var coordinatorThread: String?

    func presence(_ row: WorkflowTaskProjection) -> OrchestrationTaskPresence {
        guard let present else { return row.task.isArchived ? .archived : .live }
        return row.task.presence(present: present, coordinatorThread: coordinatorThread)
    }

    /// The default list: a visible session, an explicit handover, or no session at all.
    func isListedByDefault(_ row: WorkflowTaskProjection) -> Bool {
        ![.archived, .orphaned].contains(presence(row))
    }

    func projectIDs(_ row: WorkflowTaskProjection) -> Set<ProjectID> {
        var ids = Set(projects.filter { row.task.projectReferences.contains($0.canonicalPath) }.map(\.id))
        if let owner = row.owner {
            ids.insert(owner.projectID)
        }
        return ids
    }

    /// The names the sidebar lists, in its order; the hidden chats container is no project there.
    func projectNames(_ row: WorkflowTaskProjection) -> [String] {
        let ids = projectIDs(row)
        return projects.filter { ids.contains($0.id) && $0.kind == .project }.map(\.name)
    }

    func projectTitle(_ row: WorkflowTaskProjection) -> String {
        let ids = projectIDs(row)
        let names = projects.filter { ids.contains($0.id) }.map(\.name)
        return names.isEmpty ? String(localized: "Ohne Projekt", bundle: .main) : names.joined(separator: ", ")
    }

    func session(_ row: WorkflowTaskProjection) -> WorkspaceSession? {
        guard let owner = row.owner else { return nil }
        return sessions.session(owner.sessionID).flatMap {
            $0.accountID == owner.accountID && $0.projectID == owner.projectID && $0.threadID == owner.threadID
                ? $0 : nil
        }
    }
}

public extension EnvironmentValues {
    @Entry var workflowDocumentReader: (any WorkflowDocumentReading)?
}

/// What `cockpit_tasks` says about a row's session beyond the task itself (TC#62).
extension CockpitSessionInsight {
    /// Start and assignment of the tiles the Cockpit launched itself, earliest record first. A tile the
    /// user opened has neither on record; a Codex tile's first message comes from its catalog preview.
    static func launches(
        links: [SessionID: WorkerLink], workers: [OrchestratorWorker],
    ) -> [SessionID: (startedAt: Date, goal: String?)] {
        var launches: [SessionID: (startedAt: Date, goal: String?)] = [:]
        func note(_ tile: SessionID?, _ startedAt: Date?, _ goal: String?) {
            guard let tile, let startedAt, startedAt < launches[tile]?.startedAt ?? .distantFuture else { return }
            launches[tile] = (startedAt, goal)
        }
        for worker in workers {
            note(worker.tile.map(SessionID.init(rawValue:)), worker.startedAt, worker.handoff?.goal)
        }
        for (tile, link) in links {
            note(tile, link.startedAt, link.handoff?.goal)
        }
        return launches
    }

    /// The first non-empty line, bounded: `cockpit_tasks` passes it on as the session's label.
    static func firstLine(_ text: String?, limit: Int = 240) -> String? {
        let line = (text ?? "").split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
        return line.map { $0.count > limit ? String($0.prefix(limit - 1)) + "…" : $0 }
    }
}
