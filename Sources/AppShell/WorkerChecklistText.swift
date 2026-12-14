import CoreDomain
import Foundation

/// The task list in the worker's brief and in its result. Workers of either CLI keep their own list
/// (Claude's task tools, Codex's plan); its state reaches the requester even when the summary
/// skips open steps, or when the worker ended without one.
enum WorkerChecklistText {
    static let briefLine = "Führe für diesen Auftrag deine Aufgabenliste bzw. deinen Plan: lege die Schritte an und "
        + "halte ihren Stand aktuell. Das Cockpit zeigt sie dem Nutzer und der Ursprungssession."

    /// For the orchestrator's inventory: how far a session's own list is.
    static func inventoryNote(_ checklist: SessionChecklist?) -> String {
        guard let checklist, checklist.total > 0 else { return "" }
        let count = "\(checklist.done)/\(checklist.total)"
        if checklist.isComplete {
            return ", Aufgabenliste \(count) erledigt"
        }
        let running = checklist.activeItem.map { " (läuft: \($0.activeTitle ?? $0.title))" } ?? ""
        return ", Aufgabenliste \(count)" + running
    }

    /// The open steps a handoff carries to the next CLI, which keeps them in its own list.
    static func openSteps(_ checklist: SessionChecklist?) -> String? {
        let open = checklist?.items.filter { $0.state != .done } ?? []
        guard !open.isEmpty else { return nil }
        return "Offene Schritte der bisherigen Aufgabenliste:\n" + open.map { "- \($0.title)" }.joined(separator: "\n")
    }

    static func resultLine(_ checklist: SessionChecklist?) -> String {
        guard let checklist, checklist.total > 0 else { return "" }
        let count = "\(checklist.done)/\(checklist.total)"
        guard !checklist.isComplete else { return "\n\nAufgabenliste des Workers: alle \(count) erledigt." }
        let open = checklist.items.filter { $0.state != .done }
        let names = open.prefix(8).map { $0.state == .active ? "\($0.title) (lief gerade)" : $0.title }
        let more = open.count > names.count ? " und \(open.count - names.count) weitere" : ""
        return "\n\nAufgabenliste des Workers: \(count) erledigt. Offen: " + names.joined(separator: "; ") + more + "."
    }
}
