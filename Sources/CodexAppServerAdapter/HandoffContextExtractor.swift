import CodexAPI
import CodexAppServerProtocol
import Foundation

struct HandoffContextExtractor {
    let limits: CodexHandoffLimits

    func extract(from turns: [JSONValue], hasEarlierTurns: Bool = false) -> CodexHandoffContext {
        let items = turns.flatMap(visibleItems)
        let allMessages = items.compactMap(visibleMessage)
        let goal = allMessages.first(where: { $0.role == .user })?.text
        let lastPlan = items.reversed().compactMap(plan).first
        let selected = boundedSuffix(of: allMessages)
        return CodexHandoffContext(
            visibleHistory: selected,
            goal: goal.map { clipped($0, limit: 2000) },
            lastPlan: lastPlan.map { clipped($0, limit: 3000) },
            omittedMessageCount: allMessages.count - selected.count,
            coverage: .init(
                observedTurnCount: turns.count, hasEarlierTurns: hasEarlierTurns,
                truncatedMessageCount: zip(allMessages.suffix(selected.count), selected)
                    .filter { $0.0.text != $0.1.text }.count,
                goalWasTruncated: (goal?.count ?? 0) > 2000, planWasTruncated: (lastPlan?.count ?? 0) > 3000,
            ),
        )
    }

    private func visibleItems(_ turn: JSONValue) -> [JSONValue] {
        guard let fields = turn.objectValue else { return [] }
        if let type = fields["type"]?.stringValue?.lowercased(),
           ["user", "agent", "assistant", "message", "plan"].contains(where: type.contains) {
            return [turn]
        }
        for key in ["items", "output", "content"] where fields[key]?.arrayValue != nil {
            return fields[key]?.arrayValue ?? []
        }
        return []
    }

    func visibleMessage(_ item: JSONValue) -> CodexVisibleMessage? {
        guard let fields = item.objectValue, let type = fields["type"]?.stringValue else { return nil }
        let normalized = type.lowercased()
        let role: CodexVisibleMessageRole? = if normalized.contains("user") || fields["role"]?.stringValue == "user" {
            .user
        } else if normalized.contains("agent") || normalized.contains("assistant")
            || fields["role"]?.stringValue == "assistant" {
            .assistant
        } else {
            nil
        }
        guard let role, let text = visibleText(fields), !text.isEmpty else { return nil }
        return CodexVisibleMessage(role: role, text: text, id: fields["id"]?.stringValue)
    }

    private func plan(_ item: JSONValue) -> String? {
        guard let fields = item.objectValue,
              fields["type"]?.stringValue?.lowercased().contains("plan") == true
        else { return nil }
        return visibleText(fields)
    }

    private func visibleText(_ fields: [String: JSONValue]) -> String? {
        for key in ["text", "message", "content"] {
            if let text = text(from: fields[key]), !text.isEmpty {
                return text
            }
        }
        return nil
    }

    private func text(from value: JSONValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case let .string(text): return normalized(text)
        case let .array(parts):
            let texts = parts.compactMap { part -> String? in
                guard let fields = part.objectValue else { return part.stringValue }
                return fields["text"]?.stringValue ?? fields["content"]?.stringValue
            }
            return normalized(texts.joined(separator: "\n"))
        default: return nil
        }
    }

    private func boundedSuffix(of messages: [CodexVisibleMessage]) -> [CodexVisibleMessage] {
        var selected: [CodexVisibleMessage] = []
        var characters = 0
        for message in messages.reversed() where selected.count < limits.maximumMessages {
            let remaining = limits.maximumCharacters - characters
            guard remaining > 0 else { break }
            selected.append(.init(role: message.role, text: clipped(message.text, limit: remaining), id: message.id))
            characters += selected.last?.text.count ?? 0
        }
        return selected.reversed()
    }

    private func clipped(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(max(1, limit - 1))) + "…"
    }

    private func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
