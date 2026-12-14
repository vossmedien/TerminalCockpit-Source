import Foundation

public extension OrchestrationChatMessage {
    /// How the Cockpit's relay of an external operator's task starts (`OrchestratorMessageRequest`).
    static let operatorTaskPrefix = "Nutzerauftrag über den bestätigten externen Operator"

    /// A task an external operator relayed: stored as `.user` because it carries the user's release,
    /// but no words the user typed here. Display only; it grants and removes no authority.
    var isOperatorTask: Bool {
        role == .user && provenance == nil && text.hasPrefix(Self.operatorTaskPrefix)
    }

    var isDeliveryWatchdogLine: Bool {
        role == .coordinator && isEvent != true && inReplyTo == nil && text.hasPrefix("Watchdog: ")
    }

    var isCockpitNoticeLine: Bool {
        role == .coordinator && isEvent != true && inReplyTo == nil && workerReportAwaitingAcknowledgement != true
            && Self.noticePrefixes.contains { text.hasPrefix($0) }
    }

    private static let noticePrefixes = ["Dateiansprüche von Worker ", "[Cockpit] Ergebnis der Delegation"]

    /// The sender's own words of a relayed message, without the framing only the coordinator needs.
    /// Nil for everything else; the stored text stays the coordinator's context and the copied text.
    var relayedBody: String? {
        guard isOperatorTask || (role == .user && provenance == .externalAgentInformation),
              let header = text.range(of: "Anfrage "),
              let start = text.range(of: ":\n", range: header.upperBound ..< text.endIndex) else { return nil }
        let lines = text[start.upperBound...].split(separator: "\n", omittingEmptySubsequences: false)
        return lines.map { $0.hasPrefix("> ") ? String($0.dropFirst(2)) : $0 == ">" ? "" : String($0) }
            .joined(separator: "\n")
    }

    /// Classifies the shared history for display and bounded retention; never grants action authority.
    var isInternalCommunication: Bool {
        if isUserSessionRequest {
            return false
        }
        return provenance == .externalAgentInformation || isOperatorTask || isCockpitEvent
            || originSessionID != nil || sessionOrigin != nil || reachedSession == true
    }

    /// `answerSessionRequest` is the only writer of non-event user requests with a source ID.
    /// This also recovers existing @o messages; display grouping grants no action authority.
    var isUserSessionRequest: Bool {
        role == .user && originSessionID != nil && !isCockpitEvent
            && provenance != .externalAgentInformation && reachedSession != true
    }

    static func userSessionRequestIDs(in messages: [Self]) -> Set<UUID> {
        Set(messages.filter(\.isUserSessionRequest).map(\.id))
    }

    /// The user's conversation or the Cockpit's activity. The answer to an operator's task stays with
    /// the task, not alone among the user's words.
    static func conversation(in messages: [Self], internal showsInternal: Bool) -> [Self] {
        let requests = userSessionRequestIDs(in: messages)
        let operatorTasks = Set(messages.filter(\.isOperatorTask).map(\.id))
        return messages.filter { message in
            let answersOperator = message.inReplyTo.map(operatorTasks.contains) ?? false
            return (message.isInternalCommunication(userSessionRequests: requests) || answersOperator) == showsInternal
        }
    }

    func isInternalCommunication(userSessionRequests: Set<UUID>) -> Bool {
        if role == .coordinator, provenance != .externalAgentInformation, !isCockpitEvent,
           let inReplyTo, userSessionRequests.contains(inReplyTo) {
            return false
        }
        return isInternalCommunication
    }
}
