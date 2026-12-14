import AutomationDomain
import CockpitInboxFeature
import Foundation
import os
import ProjectFeature
import SchedulingFeature

/// Adapts native envelopes to the one existing controller. It owns no timer or execution queue.
/// An external agent's request (`ScheduleControlSource.external`) is logged with its origin, and a
/// mutating one is also announced in the coordinator chat (`externalAudit`).
@MainActor
final class CockpitScheduleControlAdapter {
    typealias Authorization = @MainActor @Sendable (
        ScheduleControlRequest, ScheduledAction?, Bool,
    ) async throws -> (@Sendable () throws -> Void)
    typealias ContextReader = @MainActor @Sendable (
        ScheduleControlRequest, UUID,
    ) async throws -> (ScheduledSessionContext, String)

    let persistence: any SchedulingPersistence
    let controller: SchedulingController
    let inbox: ScheduleControlInbox
    var authorization: Authorization?
    var contextReader: ContextReader?
    /// Posts a line to the coordinator chat; AppShell binds it to the orchestration controller.
    var externalAudit: (@MainActor @Sendable (String) async -> Void)?
    static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "schedule-control")
    private var processing = false
    var attemptedEffect = false

    init(
        persistence: any SchedulingPersistence,
        controller: SchedulingController,
        inbox: ScheduleControlInbox = .init(inbox: .standard),
    ) {
        self.persistence = persistence; self.controller = controller; self.inbox = inbox
    }

    func cycle() async {
        guard !processing, authorization != nil else { return }
        processing = true
        defer { processing = false }
        let inbox = inbox
        do {
            let receipts = try await Task.detached(priority: .utility) {
                try inbox.publishCapability()
                return try inbox.receipts()
            }.value
            for receipt in receipts where [.queued, .applying].contains(receipt.phase) {
                if Task.isCancelled {
                    return
                }
                if receipt.phase == .applying {
                    _ = try await Task.detached(priority: .utility) {
                        try inbox.transition(
                            id: receipt.request.id,
                            expected: .applying,
                            to: .unknown,
                            detail: "Früherer Wirkungsversuch unbestätigt; kein automatischer Retry.",
                        )
                    }.value
                    continue
                }
                await consume(receipt.request)
            }
        } catch { /* The original receipt remains authoritative; no effect is retried here. */ }
    }

    private func consume(_ request: ScheduleControlRequest) async {
        let inbox = inbox
        do {
            guard let authorization else { return }
            let source = try await authorization(request, nil, false)
            try source()
            _ = try await Task.detached(priority: .utility) {
                try inbox.transition(id: request.id, expected: .queued, to: .applying)
            }.value
        } catch {
            let detail = Self.refusal(
                error,
                otherwise: "SCHEDULE_CONTROL_DENIED: Native Quelle nicht aktuell freigegeben.",
            )
            _ = try? await Task.detached(priority: .utility) {
                try inbox.transition(id: request.id, expected: .queued, to: .refused, detail: detail)
            }.value
            await audit(request, phase: .refused, detail: detail)
            return
        }
        attemptedEffect = false
        do {
            let output = try await execute(request)
            _ = try await Task.detached(priority: .utility) {
                try inbox.transition(id: request.id, expected: .applying, to: .applied, outputJSON: output)
            }.value
            await audit(request, phase: .applied, detail: nil)
        } catch {
            // Authorization/validation errors precede the controller's write; other errors can follow it.
            let refused = !attemptedEffect
            let detail = refused ? Self.refusal(error, otherwise: "SCHEDULE_CONTROL_DENIED: Auftrag abgelehnt.")
                : "Wirkung unbestätigt; Originalplan und Run abgleichen, kein Retry."
            _ = try? await Task.detached(priority: .utility) {
                try inbox.transition(
                    id: request.id, expected: .applying, to: refused ? .refused : .unknown, detail: detail,
                )
            }.value
            await audit(request, phase: refused ? .refused : .unknown, detail: detail)
        }
    }

    /// The code an agent can act on: the schedule's own refusal or the control gate's (setting, token).
    static func refusal(_ error: any Error, otherwise: String) -> String {
        (error as? ScheduleControlError)?.errorDescription ?? (error as? CockpitControlRefusal)?.errorDescription
            ?? otherwise
    }

    static func oneLine(_ text: String) -> String {
        String(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : Character($0) })
    }

    /// Native sources keep their receipt as the only record. An external request is also logged with its
    /// origin, and a mutation of it is named in the coordinator chat, refused or not.
    private func audit(_ request: ScheduleControlRequest, phase: ScheduleControlReceipt.Phase, detail: String?) async {
        guard let agent = request.caller.externalAgentID else { return }
        let body = (try? JSONSerialization.jsonObject(with: Data(request.payloadJSON.utf8))) as? [String: Any]
        // The agent wrote the title: one line without control characters before it reaches the chat.
        let title = ((body?["definition"] as? [String: Any])?["title"] as? String).map(Self.oneLine)
        let line = "external schedule \(request.operation) \(request.id) by \(agent): \(phase.rawValue)"
        Self.logger.notice("\(line, privacy: .public)")
        guard !["list", "get"].contains(request.operation), let externalAudit else { return }
        let outcome = switch phase {
        case .applied: "ausgeführt"
        case .refused: "abgelehnt (\(detail ?? "ohne Grund"))"
        default: "ungeklärt, kein Retry"
        }
        let target = title.map { " „\($0.prefix(80))“" } ?? (body?["schedule_id"] as? String)
            .map { " für Plan \($0.prefix(8))" } ?? ""
        await externalAudit(
            "Zeitplan per API: externer Agent „\(agent)“, \(request.operation)\(target), \(outcome).",
        )
    }
}
