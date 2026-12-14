import CoreDomain
import Foundation

/// One conversation in the timeline: an entry, the user's replies to the session (with the
/// session's answers) and the chat with the orchestrator about it. The whole thread moves up
/// whenever something new happens in it.
struct OrchestrationFeedThread: Identifiable, Equatable {
    let root: OrchestrationDecision
    let replies: [OrchestrationDecision]
    var chat: [OrchestrationChatMessage] = []

    var id: UUID {
        root.actionID
    }

    var lastActivity: Date {
        ([root.createdAt] + replies.map(\.createdAt) + chat.map(\.createdAt)).max() ?? root.createdAt
    }

    var taskID: OrchestrationTaskID {
        root.taskID
    }

    static func threads(
        from journal: [OrchestrationDecision],
        chat: [OrchestrationChatMessage] = [],
        includeAll: Bool,
    ) -> [Self] {
        let visible = journal.filter { $0.deliveryState != .proposed }
        let ids = Set(visible.map(\.actionID))
        var replies: [UUID: [OrchestrationDecision]] = [:]
        var roots: [OrchestrationDecision] = []
        for decision in visible {
            if let parent = decision.inReplyTo, ids.contains(parent) {
                replies[parent, default: []].append(decision)
            } else {
                roots.append(decision)
            }
        }
        var discussed: [UUID: [OrchestrationChatMessage]] = [:]
        for message in chat {
            if let parent = message.inReplyTo {
                discussed[parent, default: []].append(message)
            }
        }
        return roots
            .map { Self(root: $0, replies: replies[$0.actionID] ?? [], chat: discussed[$0.actionID] ?? []) }
            .filter { includeAll || $0.root.isImportant || !$0.replies.isEmpty || !$0.chat.isEmpty }
            .sorted { $0.lastActivity > $1.lastActivity }
    }
}

/// Where a reply to an entry goes.
enum OrchestrationReplyDestination: Hashable {
    case session
    case orchestrator
}

extension OrchestrationChatMessage {
    /// A chat message about a timeline entry carries a short quote of it, so the orchestrator knows
    /// what the user refers to. The thread shows the user's own words without the quote.
    static func replyText(_ text: String, about decision: OrchestrationDecision, projectName: String) -> String {
        let subject = (decision.actionKind == .userReply ? decision.proposal : decision.reason)
            .replacingOccurrences(of: "\n", with: " ")
        let excerpt = subject.count > 280 ? String(subject.prefix(280)) + " …" : subject
        return "> Zu \(projectName): \(excerpt)\n\n" + text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The message without the quote of the entry it refers to.
    var ownText: String {
        guard inReplyTo != nil, text.hasPrefix("> "), let split = text.range(of: "\n\n") else { return text }
        return String(text[split.upperBound...])
    }
}
