import CoreDomain
import Foundation

/// What the coordinator made of a request addressed to it from inside a session.
public struct OrchestrationSessionRequestResult: Equatable, Sendable {
    /// Shown to the user.
    public let answer: String
    /// A goal condition to set in the session with `/goal`.
    public let goal: String?
    /// A message to type into the session.
    public let message: String?
    /// Further things the coordinator does itself, e.g. start a worker for this session.
    public var actions: [OrchestratorAction] = []
    /// The coordinator was not reachable or failed; its answer says why, already recorded.
    public var failed = false
    /// It failed only because the coordinator was busy, timed out or not reachable: the same
    /// request may be planned again once the coordinator is free.
    public var retryable = false
}

public extension OrchestrationController {
    /// The user addressed the coordinator with "@orchestrator" in a session's input. The request
    /// and the reply appear in the coordinator chat; the result says what to do in the session.
    /// With `recordsReply` false the caller records the reply once it knows what happened to the
    /// goal and the message (`recordSessionReply`); `requestID` is the user message's ID. `busyWait`
    /// bounds the wait for another coordinator call, `turnLimit` this one's own call.
    func answerSessionRequest(
        sessionID: SessionID, sessionTitle: String, request: String, fullMessage: String, recordsUser: Bool = true,
        recordsReply: Bool = true, requestID: UUID = UUID(), busyWait: Duration = .seconds(600),
        turnLimit: Duration? = nil,
    ) async -> OrchestrationSessionRequestResult {
        if recordsUser {
            appendChat(.init(
                id: requestID, role: .user, text: "@\(sessionTitle): \(request)", sessionOrigin: sessionTitle,
                originSessionID: sessionID,
            ))
        }
        let origin = ReplyOrigin(requestID: requestID, sessionID: sessionID, title: sessionTitle, records: recordsReply)
        try? await persist()
        guard await waitForEvaluationToFinish(timeout: busyWait), state.settings.enabled,
              let accountID = state.settings.orchestratorAccountID else {
            var busy = OrchestrationSessionRequestResult(
                answer: OrchestrationError.unavailable.localizedDescription, goal: nil, message: nil,
            )
            busy.retryable = state.settings.enabled && state.settings.orchestratorAccountID != nil
            return record(busy, origin: origin, failed: true)
        }
        isEvaluating = true
        defer { isEvaluating = false }
        if let refreshCockpitInventory {
            cockpitInventory = await refreshCockpitInventory([])
        }
        let prompt = sessionRequestPrompt(
            sessionID: sessionID,
            title: sessionTitle,
            request: request,
            full: fullMessage,
        )
        do {
            let result = try await withinTurnLimit(turnLimit) {
                try await self
                    .runCoordinator(.sessionRequest, accountID: accountID, prompt: prompt, escalated: false) {}
            }
            return record(Self.sessionRequestResult(from: result.reply ?? ""), origin: origin)
        } catch {
            var answer = OrchestrationSessionRequestResult(answer: error.localizedDescription, goal: nil, message: nil)
            answer.retryable = (error as? OrchestrationError).map {
                $0 == .unavailable || $0 == .evaluationTimedOut
            } ?? false
            return record(answer, origin: origin, failed: true)
        }
    }

    /// The coordinator's reply to a session's request, with what the Cockpit did about it.
    func recordSessionReply(_ text: String, requestID: UUID, sessionID: SessionID, sessionTitle: String, failed: Bool) {
        appendChat(.init(
            role: .coordinator, text: text, inReplyTo: requestID, sessionOrigin: sessionTitle,
            outcome: failed ? .failed : .answered, originSessionID: sessionID,
        ))
        Task { try? await persist() }
    }
}

struct ReplyOrigin {
    let requestID: UUID
    let sessionID: SessionID
    let title: String
    let records: Bool
}

extension OrchestrationController {
    /// A failure is recorded at once, whoever records the reply; the goal is never shown as a
    /// bare "/goal" line as if it had run.
    private func record(
        _ result: OrchestrationSessionRequestResult, origin: ReplyOrigin, failed: Bool = false,
    ) -> OrchestrationSessionRequestResult {
        var result = result
        result.failed = failed
        if origin.records || failed {
            recordSessionReply(
                result.answer, requestID: origin.requestID, sessionID: origin.sessionID, sessionTitle: origin.title,
                failed: failed,
            )
        }
        return result
    }

    func sessionRequestPrompt(sessionID: SessionID, title: String, request: String, full: String) -> String {
        let task = state.tasks.last { !$0.isArchived && $0.responsibleSession?.sessionID == sessionID }
        let recent = task.flatMap { snapshots[$0.id]?.recentMessages.suffix(6) }.map(Array.init) ?? []
        let chat = chatFolder?(sessionID).map {
            "Die Kachel ist ein projektunabhängiger Chat mit eigenem Ordner \($0); eigene Projektdateien "
                + "liest dieser Ordner nicht. Eine neue Session in einem ausdrücklich genannten Projekt "
                + "startest du trotzdem mit session_starten und „projekt“; die Projektgrenze der Kachel "
                + "verbietet das nicht.\n"
        } ?? ""
        return """
        Der Nutzer spricht dich als Orchestrator direkt aus der Kachel \(sessionID.rawValue.uuidString) \
        („\(title)“) an. „diese“, „hier“ oder ein leeres Ziel in aktionen meint genau diese Kachel.
        \(chat)Anfrage an dich: \(request)
        Seine ganze Nachricht (der Teil vor der Anfrage ging an die Session selbst): \(full)
        Bisheriges Ziel oder Auftrag der Session: \(task?.source.goal ?? "unbekannt")
        Letzte Nachrichten der Session:
        \(recent.joined(separator: "\n"))
        Bisheriger Chat des Nutzers mit dir (gilt als Absprache weiter):
        \(OrchestrationPrompt.chatHistory(state.chat ?? [], count: 8))

        Erledige die Anfrage. Beschreibe in antwort nur, was du veranlasst. Schreibe nie, ein Ziel sei \
        gesetzt, eine Nachricht angekommen oder etwas erledigt: das Cockpit gibt Ziel und Nachricht ein \
        und meldet Eingabe und Bestätigung selbst im Chat. Soll ein Ziel gesetzt werden, formuliere es \
        als eine vollständige, prüfbare Zielbedingung auf Deutsch in einer Zeile, höchstens 650 Zeichen. \
        Gib findings als leere Liste zurück und antworte im Feld reply ausschließlich mit JSON:
        {"antwort": "kurze Antwort an den Nutzer", "goal": "Zielbedingung oder null", \
        "nachricht": "Anweisung an die Session oder null", "aktionen": []}
        Weitere Handlungen (z. B. Worker-Sessions für diese Session starten) gehören in "aktionen".
        Fragen nach Sessions, Kacheln oder wer woran arbeitet beantwortest du nur aus dem Cockpit-Bestand \
        unten: nenne Projekt, Titel der Session und ihren Anbieter. Steht sie dort nicht, sag genau das; \
        vermute keine Anzeige- oder Sync-Fehler beim Nutzer.
        \(OrchestratorActions.format(inventory: cockpitInventory))
        """
    }

    nonisolated static func sessionRequestResult(from reply: String) -> OrchestrationSessionRequestResult {
        struct Payload: Decodable {
            let antwort: String?
            let goal: String?
            let nachricht: String?
            let aktionen: [OrchestratorAction]?
        }
        guard let start = reply.firstIndex(of: "{"), let end = reply.lastIndex(of: "}"),
              let payload = try? JSONDecoder().decode(Payload.self, from: Data(reply[start ... end].utf8))
        else { return .init(answer: reply.trimmingCharacters(in: .whitespacesAndNewlines), goal: nil, message: nil) }
        let clean: (String?) -> String? = { value in
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty || trimmed == "null" ? nil : trimmed
        }
        var result = OrchestrationSessionRequestResult(
            answer: clean(payload.antwort) ?? "", goal: clean(payload.goal), message: clean(payload.nachricht),
        )
        result.actions = payload.aktionen ?? []
        return result
    }
}
