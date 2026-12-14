import Foundation

/// A bounded, retained conversation window. Incomplete reads never erase known messages.
/// Callers must scope the window to the same session, account and native thread.
public enum CompanionMessageHistory {
    public typealias Message = CompanionSessionSnapshot.Message

    public static func merge(_ previous: [Message], incoming: [Message]) -> [Message] {
        var result = previous.map(identified)
        guard !incoming.isEmpty else { return bounded(result) }
        let overlap = longestOverlap(result, incoming)
        if overlap.length > 0 {
            for offset in 0 ..< overlap.length {
                let index = overlap.start + offset
                result[index] = updating(result[index], with: incoming[offset])
            }
        }
        for message in incoming.dropFirst(overlap.length) {
            if let id = message.id, let index = result.firstIndex(where: { $0.id == id }) {
                result[index] = updating(result[index], with: message)
            } else {
                result.append(identified(message))
            }
        }
        return bounded(result)
    }

    private static func longestOverlap(_ previous: [Message], _ incoming: [Message]) -> (start: Int, length: Int) {
        var best = (start: 0, length: 0)
        for start in previous.indices {
            var count = 0
            while start + count < previous.count, count < incoming.count,
                  matches(previous[start + count], incoming[count]) {
                count += 1
            }
            if count > 0, count >= best.length {
                best = (start, count)
            }
        }
        return best
    }

    private static func matches(_ previous: Message, _ incoming: Message) -> Bool {
        if let left = previous.id, let right = incoming.id,
           !left.hasPrefix("local:"), !right.hasPrefix("local:") {
            return left == right
        }
        if previous.isObservedTime == false, incoming.isObservedTime == false, previous.at != incoming.at {
            return false
        }
        return previous.text.trimmingCharacters(in: .whitespacesAndNewlines)
            == incoming.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func identified(_ message: Message) -> Message {
        guard message.id == nil else { return message }
        return Message(
            at: message.at, text: message.text, id: "local:\(UUID().uuidString)",
            isObservedTime: message.isObservedTime,
        )
    }

    private static func updating(_ old: Message, with new: Message) -> Message {
        // A shorter live/payload-limited window cannot replace an already known full segment.
        let text = new.text.count >= old.text.count ? new.text : old.text
        let hasNativeTime = old.isObservedTime == true && new.isObservedTime == false
        return Message(
            at: hasNativeTime ? new.at : old.at, text: text, id: preferredID(old.id, new.id),
            isObservedTime: hasNativeTime ? new.isObservedTime : old.isObservedTime ?? new.isObservedTime,
        )
    }

    private static func preferredID(_ old: String?, _ new: String?) -> String? {
        if let old, !old.hasPrefix("local:"), new?.hasPrefix("local:") == true {
            return old
        }
        return new ?? old
    }

    private static func bounded(_ messages: [Message]) -> [Message] {
        Array(messages.suffix(CompanionSessionSnapshot.maximumMessages))
    }
}
