import CoreDomain
import Foundation

public extension OrchestrationController {
    /// How long after a restart an unanswered "@o" request is still answered; older ones are
    /// reported as lost, so the user knows to ask again.
    static let sessionRequestRecovery: TimeInterval = 15 * 60

    /// "@o" requests from tiles that got no reply, e.g. because the Cockpit quit meanwhile: the
    /// recent ones to answer again, the older ones to report as lost.
    func openSessionRequests(
        now: Date = Date(),
    ) -> (recent: [OrchestrationChatMessage], lost: [OrchestrationChatMessage]) {
        let chat = state.chat ?? []
        let answered = Set(chat.compactMap { $0.role == .coordinator ? $0.inReplyTo : nil })
        let open = chat.filter {
            $0.role == .user && !$0.isCockpitEvent && $0.originSessionID != nil && !answered.contains($0.id)
        }
        let recent = open.filter { now.timeIntervalSince($0.createdAt) <= Self.sessionRequestRecovery }
        return (recent, open.filter { now.timeIntervalSince($0.createdAt) > Self.sessionRequestRecovery })
    }

    /// Tells the tile's user their request was lost and must be sent again.
    func reportLostSessionRequest(_ message: OrchestrationChatMessage) {
        guard let sessionID = message.originSessionID else { return }
        let origin = message.sessionOrigin ?? sessionID.rawValue.uuidString
        recordSessionReply(
            String(
                localized: "Anfrage aus \(origin) nicht beantwortet (Cockpit beendet); bitte erneut senden.",
                bundle: .main,
            ),
            requestID: message.id, sessionID: sessionID, sessionTitle: origin, failed: true,
        )
    }

    /// Closes a chat request the Cockpit lost on a restart with the reply it never got, so the person
    /// reads what became of it (16:19 and 16:20 on 31.10.2026 stayed open without a word). No model
    /// turn: a queue that just failed must not be what the status depends on. True once nothing is
    /// left to do, also when a real answer came first; false while the history is not readable yet.
    func noteInterruptedChatRequest(_ requestID: UUID, text: String) async -> Bool {
        guard !chatMessages.isEmpty else { return false }
        guard chatMessages.contains(where: { $0.id == requestID && $0.role == .user }),
              !hasChatRequest(requestID) else { return true }
        if !chatMessages.contains(where: { $0.role == .coordinator && $0.inReplyTo == requestID }) {
            appendChat(
                .init(role: .coordinator, text: text, inReplyTo: requestID, outcome: .failed), inferReplyTo: false,
            )
        }
        // The caller stops naming this request for good, so only a stored reply may answer true.
        do {
            try await persist()
            return true
        } catch {
            return false
        }
    }

    /// A Cockpit line the user can act on: it names no session, so it stays in the user's own chat
    /// instead of the internal view, and it answers none of the user's messages.
    func noteForUser(_ text: String) async {
        appendChat(.init(role: .coordinator, text: text), inferReplyTo: false)
        try? await persist()
    }

    /// The request's own words, without the "@Session: " prefix the chat shows.
    static func requestText(of message: OrchestrationChatMessage) -> String {
        guard let origin = message.sessionOrigin, message.text.hasPrefix("@\(origin): ") else { return message.text }
        return String(message.text.dropFirst(origin.count + 3))
    }

    /// What became of a goal, a message or the user's text for a tile, shown with that tile.
    /// `reached` says the orchestrator's input arrived there (`OrchestrationChatMessage.reachedSession`).
    /// `event`: something the Cockpit did that is no word of the orchestrator's, e.g. a note between
    /// two sessions; the orchestrator's history names the Cockpit as its speaker.
    func noteSessionEvent(
        _ text: String, sessionID: SessionID, sessionTitle: String, failed: Bool, reached: Bool = false,
        event: Bool = false,
    ) async {
        appendChat(.init(
            role: .coordinator, text: text, isEvent: event ? true : nil, sessionOrigin: sessionTitle,
            outcome: failed ? .failed : .answered, originSessionID: sessionID,
            reachedSession: reached && !failed ? true : nil,
        ))
        try? await persist()
    }
}
