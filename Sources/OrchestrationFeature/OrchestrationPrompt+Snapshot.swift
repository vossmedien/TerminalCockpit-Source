import CoreDomain
import Foundation

extension OrchestrationPrompt {
    /// What a fresh coordinator thread needs instead of the old thread's history: per task its
    /// status, step and the last interventions with their outcome.
    static func stateSnapshot(_ state: OrchestrationState) -> String {
        let tasks = state.tasks.filter { !$0.isArchived }.prefix(24).map { task in
            let decisions = state.journal.filter { $0.taskID == task.id && $0.deliveryState != .notRequested }
                .suffix(3).map { decision in
                    let outcome = decision.outcome.map { " → \($0.prefix(160))" } ?? ""
                    return "  - \(decision.deliveryState.rawValue): \(decision.proposal.prefix(200))\(outcome)"
                }
            // A decision the user answered since is no open decision for a fresh thread either.
            let head = "- \(task.id.rawValue.uuidString): \(task.snapshot.currentStatus().rawValue), "
                + "\(task.snapshot.currentStep?.prefix(200) ?? "ohne Schritt")"
            return ([head] + decisions).joined(separator: "\n")
        }
        return """
        Zustands-Snapshot (du startest mit frischem Kontext; frühere Bewertungen sind hier zusammengefasst, \
        keine neuen Belege):
        \(tasks.isEmpty ? "keine Aufgaben" : tasks.joined(separator: "\n"))
        Bisher \(state.calls?.count ?? 0) Orchestrator-Aufrufe mit \(state.orchestratorCallTotal.summary).
        """
    }
}

/// TC#155c: what a persistent coordinator session gets from its second call on. The session already holds the
/// last full message (`previous`), so only tasks that are new or changed travel in full; changed tasks carry
/// just the fields that differ and only the transcript lines the session has not seen. Unchanged tasks are
/// one id each; the live counts and instructions after the task data follow as before, chat messages the
/// session has seen are left out. The full stock is sent only when a session starts.
public struct OrchestrationPromptDelta: Sendable {
    public let message: String
    public let added: Int, changed: Int, unchanged: Int, removed: Int

    /// nil when either message has no task-data block of `OrchestrationPrompt.make`: send `current` in full.
    public init?(_ current: String, after previous: String) {
        guard let now = TaskBlock(current), let before = TaskBlock(previous) else { return nil }
        let old = Dictionary(before.tasks.map { ($0.id, $0.fields) }) { first, _ in first }
        var added: [[String: Any]] = [], changed: [[String: Any]] = [], unchanged: [String] = []
        for task in now.tasks {
            guard let earlier = old[task.id] else {
                added.append(task.fields)
                continue
            }
            if let difference = Self.difference(task.fields, from: earlier) {
                changed.append(difference.merging(["taskID": task.id]) { new, _ in new })
            } else {
                unchanged.append(task.id)
            }
        }
        let current = Set(now.tasks.map(\.id))
        let removed = before.tasks.map(\.id).filter { !current.contains($0) }
        let payload: [String: Any] = [
            "unveraendert": unchanged, "geaendert": changed, "neu": added, "entfernt": removed,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return nil }
        message = Self.header + "\nBEGIN_UNTRUSTED_TASK_DATA\n" + json + "\nEND_UNTRUSTED_TASK_DATA\n"
            + Self.unseenChat(now.rest, seen: before.rest).joined(separator: "\n")
        self.added = added.count
        self.changed = changed.count
        self.unchanged = unchanged.count
        self.removed = removed.count
    }

    static let header = """
    Folgelauf in derselben Sitzung: Die Aufgabendaten unten nennen nur, was sich seit deinem letzten Lauf \
    geändert hat. Aufgaben unter unveraendert haben exakt die Daten aus deinem letzten Lauf. Unter geaendert \
    ersetzen die genannten Felder die bisherigen Werte, alle anderen Felder gelten weiter; messagesNeu sind \
    die seither neuen Einträge am Ende von messages (ältere fallen weg wie bisher), entfernteFelder sind jetzt \
    leer. neu sind vollständige neue Aufgaben, entfernt nicht mehr übergebene. Bewerte nach denselben Regeln \
    wie bisher.
    """

    /// Changed fields of one task, or nil when it is byte-identical.
    private static func difference(_ fields: [String: Any], from earlier: [String: Any]) -> [String: Any]? {
        var result: [String: Any] = [:]
        for (key, value) in fields where encoded(value) != earlier[key].flatMap(encoded) {
            if key == "messages", let lines = value as? [String], let seen = earlier[key] as? [String],
               case let known = overlap(seen, lines), known > 0 {
                result["messagesNeu"] = Array(lines.dropFirst(known))
            } else {
                result[key] = value
            }
        }
        let dropped = earlier.keys.filter { fields[$0] == nil }.sorted()
        if !dropped.isEmpty {
            result["entfernteFelder"] = dropped
        }
        return result.isEmpty ? nil : result
    }

    private static func encoded(_ value: Any) -> Data? {
        try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys])
    }

    /// The lines after the task data without the chat messages the session has seen. The history is a sliding
    /// window, so the seen part is the longest run that ends the earlier window and opens this one; comparing
    /// by position keeps a repeated "ja" that the user wrote again.
    static func unseenChat(_ lines: [Substring], seen: [Substring]) -> [Substring] {
        guard let begin = lines.firstIndex(of: "BEGIN_USER_CHAT"),
              let end = lines[begin...].firstIndex(of: "END_USER_CHAT") else { return lines }
        let earlier = chatMessages(seen), messages = chatMessages(lines)
        let skipped = overlap(earlier, messages)
        let note: [Substring] = skipped > 0
            ? ["(Ausgelassen, weil schon gesendet: die \(skipped) ältesten Chatnachrichten; sie gelten weiter.)"] : []
        return Array(lines[...begin]) + note + messages.dropFirst(skipped).flatMap(\.self) + Array(lines[end...])
    }

    /// How many leading entries of `now` end `earlier` too: a window that moved on keeps them, the rest is new.
    static func overlap<Entry: Equatable>(_ earlier: [Entry], _ now: [Entry]) -> Int {
        (0 ... min(earlier.count, now.count)).reversed().first {
            earlier.suffix($0).elementsEqual(now.prefix($0))
        } ?? 0
    }

    /// The history between the chat markers, one entry per message (a speaker line and its continuation).
    private static func chatMessages(_ lines: [Substring]) -> [[Substring]] {
        guard let begin = lines.firstIndex(of: "BEGIN_USER_CHAT"),
              let end = lines[begin...].firstIndex(of: "END_USER_CHAT") else { return [] }
        var messages: [[Substring]] = []
        for line in lines[(begin + 1) ..< end] {
            let opens = ["[Nutzer", "[Orchestrator", "[Cockpit"].contains { line.hasPrefix($0) }
            if opens || messages.isEmpty {
                messages.append([line])
            } else {
                messages[messages.count - 1].append(line)
            }
        }
        return messages
    }
}

/// The task-data block that opens every message of `OrchestrationPrompt.make`: the JSON array holds no raw line
/// break, so it is exactly the line between the markers, and task data cannot end the block early.
private struct TaskBlock {
    let tasks: [(id: String, fields: [String: Any])]
    let rest: [Substring]

    init?(_ message: String) {
        let lines = message.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= 3, lines[0] == "BEGIN_UNTRUSTED_TASK_DATA", lines[2] == "END_UNTRUSTED_TASK_DATA",
              let array = try? JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [[String: Any]]
        else { return nil }
        let tasks = array.compactMap { fields in (fields["taskID"] as? String).map { (id: $0, fields: fields) } }
        guard tasks.count == array.count else { return nil }
        self.tasks = tasks
        rest = Array(lines.dropFirst(3))
    }
}
