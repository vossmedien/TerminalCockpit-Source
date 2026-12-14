import CockpitInboxFeature
import CoreDomain
import Foundation
import ReleaseChannelFeature
import SwiftUI

/// Which part of the orchestration overview is shown.
enum OrchestrationOverviewFilter: String, CaseIterable, Identifiable {
    case all
    case attention
    case running
    case finished

    var id: Self {
        self
    }

    func title(count: Int?) -> String {
        let name = switch self {
        case .all: String(localized: "Alle", bundle: .main)
        case .attention: String(localized: "Braucht dich", bundle: .main)
        case .running: String(localized: "Läuft", bundle: .main)
        case .finished: String(localized: "Fertig", bundle: .main)
        }
        guard let count, count > 0 else { return name }
        return "\(name) \(count)"
    }

    func shows(_ section: Self) -> Bool {
        self == .all || self == section
    }
}

/// Supervised projects split into what still runs and what is done. A project the orchestrator
/// judged complete but whose session works again counts as running: the live state wins. A decision
/// the user answered in the session since no longer puts its project first (`status`, the status as
/// far as it still holds).
struct OrchestrationOverviewGroups: Equatable {
    let running: [OrchestrationTask]
    let finished: [OrchestrationTask]

    init(
        tasks: [OrchestrationTask], status: (OrchestrationTask) -> OrchestrationTaskStatus = \.snapshot.status,
        isWorking: (OrchestrationTask) -> Bool,
    ) {
        let done = tasks.filter { $0.snapshot.status == .completed && !isWorking($0) }
        let doneIDs = Set(done.map(\.id))
        func rank(_ task: OrchestrationTask) -> Int {
            status(task).overviewRank
        }
        running = tasks.filter { !doneIDs.contains($0.id) }.sorted { rank($0) < rank($1) }
        finished = done
    }
}

extension OrchestrationTaskStatus {
    /// Projects that need a decision come first, finished ones last.
    var overviewRank: Int {
        switch self {
        case .decisionRequired: 0
        case .working: 1
        case .waiting: 2
        case .unknown: 3
        case .completed: 4
        }
    }
}

/// Finds the session the orchestrator names in a button: its tile ID, else the one tile with that
/// "Projekt · Titel", title or project. Two tiles with the same name open neither: a guess once
/// opened the other "FillIt" agent.
enum OrchestrationSessionLookup {
    static func session(named name: String, in sessions: [WorkspaceSession]) -> WorkspaceSession? {
        let wanted = name.trimmingCharacters(in: .whitespaces)
        let lowered = wanted.lowercased()
        if lowered.count >= 6, lowered.allSatisfy({ $0.isHexDigit || $0 == "-" }) {
            let byID = sessions.filter { $0.id.rawValue.uuidString.lowercased().hasPrefix(lowered) }
            if !byID.isEmpty {
                return byID.count == 1 ? byID[0] : nil
            }
        }
        // "Projekt · veralteter Titel" still names the project's only session, never one of two.
        let projectPart = wanted.components(separatedBy: " · ").first ?? wanted
        let rules: [(WorkspaceSession) -> Bool] = [
            { wanted == "\($0.project) · \($0.session)" }, { $0.session == wanted }, { $0.project == wanted },
            { $0.project == projectPart },
        ]
        for rule in rules {
            let matches = sessions.filter(rule)
            if !matches.isEmpty {
                return matches.count == 1 ? matches[0] : nil
            }
        }
        return nil
    }
}

/// Opens a session named in an orchestrator button, wherever the answer is shown.
struct OrchestrationSessionOpener {
    let open: @MainActor (String) -> Void

    @MainActor
    func callAsFunction(_ name: String) {
        open(name)
    }
}

extension EnvironmentValues {
    @Entry var orchestrationOpenSession: OrchestrationSessionOpener?
}
