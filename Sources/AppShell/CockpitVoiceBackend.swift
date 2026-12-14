import CockpitInboxFeature
import CompanionAPI
import CompanionFeature
import CoreDomain
import Diagnostics
import Foundation
import OrchestrationFeature
import ReleaseChannelFeature
import VoiceConversationAPI

extension CockpitRootView {
    /// A text turn from either device. The request ID is persisted before crossing a session
    /// boundary. Repeating the ID returns the prior result, or an explicit uncertain delivery.
    func executeVoice(
        _ request: VoiceBackendRequest, fromPhone: Bool = false, execution: CockpitCompanionExecution? = nil,
    ) async -> VoiceBackendReply {
        if fromPhone, execution?.isCurrent != true {
            return .init(request: request, status: .rejected, text: "Die Gerätefreigabe ist nicht mehr gültig.")
        }
        let admittedExecution: CockpitCompanionExecution?
        do {
            admittedExecution = if fromPhone {
                try execution?.admitted()
            } else {
                execution
            }
        } catch {
            return .init(request: request, status: .rejected, text: "Die Gerätefreigabe ist nicht mehr gültig.")
        }
        if let prior = VoiceDispatchLedger.begin(
            request,
            fromPhone: fromPhone,
            authentication: execution?.permit.authentication,
        ) {
            return prior
        }
        let reply: VoiceBackendReply = if let targetID = request.targetSessionID {
            await submitVoiceToSession(request, targetID: targetID, execution: admittedExecution)
        } else if fromPhone, let orchestration, let execution = admittedExecution {
            await answerPhoneVoice(request, controller: orchestration, execution: execution)
        } else if let orchestration {
            // Opening a session is steering: from the iPhone only at the "Steuern" level.
            await orchestration.answerVoice(
                request, startsSessions: !fromPhone || CockpitCompanion.shared.level >= .steer,
            )
        } else {
            .init(request: request, status: .failed, text: "Der Orchestrator ist nicht verbunden.")
        }
        VoiceDispatchLedger.finish(reply, for: request, authentication: execution?.permit.authentication)
        return reply
    }

    private func submitVoiceToSession(
        _ request: VoiceBackendRequest, targetID: UUID, execution: CockpitCompanionExecution?,
    ) async -> VoiceBackendReply {
        guard execution?.isCurrent ?? true,
              let session = workspaceSessions.first(where: { $0.id.rawValue == targetID }),
              runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true else {
            // The conversation drops the target when its list no longer offers it; this says
            // which session ended and what to do instead of a bare refusal.
            let name = workspaceSessions.first { $0.id.rawValue == targetID }
                .map { "„\(SessionDisplayName.label(for: $0, among: workspaceSessions))“" } ?? "Die ausgewählte Session"
            return .init(
                request: request, status: .rejected,
                text: "\(name) läuft nicht mehr; nichts wurde gesendet. Wähle als Ziel den Orchestrator: "
                    + "Er beantwortet die Frage oder startet auf deinen Wunsch eine neue Session.",
            )
        }
        if let orchestration,
           let task = orchestration.state.tasks.first(where: {
               !$0.isArchived && $0.responsibleSession?.sessionID == session.id
           }) {
            guard orchestration.state.settings.enabled, !orchestration.isPaused,
                  orchestration.state.settings.mode != .observe,
                  task.responsibleSession.map({ orchestration.state.settings.selectedSessions.contains($0) }) == true
            else {
                return .init(
                    request: request,
                    status: .rejected,
                    text: "Diese Session ist derzeit nicht für Aufträge freigegeben.",
                )
            }
            return await orchestration.submitVoiceInstruction(
                request,
                taskID: task.id,
                authorize: execution?.authorize,
            )
        }
        return .init(
            request: request, status: .rejected,
            text: "Diese Session ist noch nicht für bestätigte Aufträge verbunden. "
                + "Bitte sie in der Orchestrierung auswählen und anschließend erneut sprechen.",
        )
    }

    private func answerPhoneVoice(
        _ request: VoiceBackendRequest, controller: OrchestrationController, execution: CockpitCompanionExecution,
    ) async -> VoiceBackendReply {
        let actions: OrchestratorChatActions = CockpitCompanion.shared.level >= .steer ? .startSession : .readOnly
        guard let response = await controller.sendChat(
            request.text, requestID: request.id, actions: actions, authorize: execution.authorize,
            executeActions: { await performCompanionChatActions(
                $0,
                asking: nil,
                request: request.text,
                execution: execution,
            ) },
        ) else { return .init(request: request, status: .failed, text: "Keine Zustellung bestätigt.") }
        return .init(request: request, status: response.outcome == .failed ? .failed : .answered, text: response.text)
    }
}

/// Every voice turn by request ID, so a retry of the same turn gets its reply instead of a second
/// delivery. Texts are stored without keys, tokens and passwords (`redactSecrets`): a pasted OpenAI
/// key sat here in plain text (audit 30.09.2026). A retry is therefore recognised by its IDs and
/// target, not by its words; `VoiceDispatchLedgerPrivacy` trims the ledger.
@MainActor
enum VoiceDispatchLedger {
    private struct Authentication: Codable, Equatable {
        let payloadDigest: Data
        let pairID: UUID
        let epoch: UInt64
        let senderID: UUID
        let recipientID: UUID
        init(_ source: CompanionPayloadAuthentication) {
            payloadDigest = source.payloadDigest; pairID = source.pairID; epoch = source.epoch
            senderID = source.senderID; recipientID = source.recipientID
        }
    }

    private struct Entry: Codable {
        let request: VoiceBackendRequest
        let fromPhone: Bool
        var reply: VoiceBackendReply?
        let authentication: Authentication?
    }

    private static let key = "cockpit.voice.dispatch-ledger"

    static func begin(
        _ request: VoiceBackendRequest, fromPhone: Bool, defaults: UserDefaults = .cockpit,
        authentication: CompanionPayloadAuthentication? = nil,
    ) -> VoiceBackendReply? {
        guard var entries = load(defaults) else {
            return .init(
                request: request,
                status: .failed,
                text: "Zustellverlauf ist beschädigt. Kein Auftrag wurde gesendet.",
            )
        }
        if let existing = entries[request.id] {
            guard sameTurn(existing.request, request), existing.fromPhone == fromPhone,
                  existing.authentication == authentication.map(Authentication.init) else {
                return .init(request: request, status: .rejected, text: "Anfrage-ID gehört zu einem anderen Turn.")
            }
            return existing.reply ?? .init(
                request: request, status: .failed,
                text: "Zustellung nach Unterbrechung unklar. Bitte den Sessionstand prüfen.",
            )
        }
        entries[request.id] = Entry(
            request: redacted(request),
            fromPhone: fromPhone,
            authentication: authentication.map(Authentication.init),
        )
        save(entries, defaults)
        return nil
    }

    /// The reply a retry of this turn gets, redacted like the request.
    static func finish(
        _ reply: VoiceBackendReply, for request: VoiceBackendRequest, defaults: UserDefaults = .cockpit,
        authentication: CompanionPayloadAuthentication? = nil,
    ) {
        guard reply.matches(request), var entries = load(defaults), let entry = entries[request.id],
              sameTurn(entry.request, request),
              entry.authentication == authentication.map(Authentication.init) else { return }
        entries[request.id]?.reply = .init(
            request: entry.request, status: reply.status, text: SensitiveValueRedactor().redactSecrets(reply.text),
        )
        save(entries, defaults)
    }

    /// The same turn: request ID, conversation, turn and target. The words are stored redacted and
    /// cannot be compared.
    private static func sameTurn(_ stored: VoiceBackendRequest, _ request: VoiceBackendRequest) -> Bool {
        stored.id == request.id && stored.conversationID == request.conversationID
            && stored.turnID == request.turnID && stored.targetSessionID == request.targetSessionID
    }

    private static func redacted(_ request: VoiceBackendRequest) -> VoiceBackendRequest {
        VoiceBackendRequest(
            id: request.id, conversationID: request.conversationID, turnID: request.turnID,
            targetSessionID: request.targetSessionID, text: SensitiveValueRedactor().redactSecrets(request.text),
        )
    }

    /// The request as stored: its IDs and target, its words without secrets.
    static func metadata(
        for id: UUID, defaults: UserDefaults = .cockpit,
    ) -> (request: VoiceBackendRequest, fromPhone: Bool)? {
        load(defaults)?[id].map { ($0.request, $0.fromPhone) }
    }

    private static func load(_ defaults: UserDefaults) -> [UUID: Entry]? {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return try? JSONDecoder().decode([UUID: Entry].self, from: data)
    }

    private static func save(_ entries: [UUID: Entry], _ defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: key)
        }
    }
}
