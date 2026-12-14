import CodexAppServerProtocol
import CoreDomain
import Foundation
import OrchestrationFeature

extension CodexOrchestrationRuntime {
    /// The user's last own turn among the turns read (`OrchestrationUserTurn`), and how many of the
    /// snapshot's messages (`messages(from:maximumItems:)` of the same turns) came before it.
    struct UserTurn: Equatable {
        let at: Date
        let messagesBefore: Int
    }

    /// A turn the user's message started counts from its start, a message steered into a running
    /// turn from the turn's end (its own time is not reported), the start while the turn still runs.
    /// `turns` as the thread lists them, newest first.
    static func userTurn(in turns: [TurnRecord], session: SessionID, maximumItems: Int = 50) -> UserTurn? {
        var entries: [(input: OrchestrationUserTurn.Input, turn: String, item: Int)] = []
        for turn in turns.sorted(by: { ($0.startedAt ?? 0) < ($1.startedAt ?? 0) }) {
            guard let started = turn.startedAt.map(date) else { continue }
            var messages = 0
            for (item, value) in turn.items.enumerated()
                where value.objectValue?["type"]?.stringValue == "userMessage" {
                let text = userText(of: value) ?? ""
                let at = messages == 0 ? started : turn.completedAt.map(date) ?? started
                entries.append((.init(text: text, at: at, since: started), turn.id, item))
                messages += 1
            }
        }
        guard let own = OrchestrationUserTurn.newestOwn(entries.map(\.input), session: session) else { return nil }
        let entry = entries[own]
        let window = turns.lazy.flatMap { turn in turn.items.indices.reversed().map { (turn, $0) } }
            .prefix(maximumItems).reversed()
        let before = window.prefix { $0.0.id != entry.turn || $0.1 != entry.item }
        let inWindow = before.count < window.count
        let count = before.count { message(from: $0.0.items[$0.1]) != nil }
        return .init(at: entry.input.at, messagesBefore: inWindow ? count : 0)
    }

    private static func date(_ seconds: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    private static func userText(of item: JSONValue) -> String? {
        let texts = item.objectValue?["content"]?.arrayValue?.compactMap { value -> String? in
            guard value.objectValue?["type"]?.stringValue == "text" else { return nil }
            return value.objectValue?["text"]?.stringValue
        } ?? []
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }
}
