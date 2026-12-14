import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    /// Explicit direct-chat bulk request + existing YOLO steering consent. Reuses the user's
    /// selected Codex coordinator account/model, without widening session permissions.
    func beginRequestedClaudeMigration(reference: String? = nil, instruction: String? = nil) {
        guard !CockpitClaudeMigration.isRunning else { return }
        let ids: Set<SessionID>
        do {
            ids = try requestedClaudeMigrationSessions(reference)
            guard !ids.isEmpty else {
                throw ClaudeMigrationError("Es sind keine passenden offenen Claude-Sessions mehr vorhanden.")
            }
        } catch {
            Task { await orchestration?.noteInChat(error.localizedDescription, visible: true) }
            return
        }
        claudeMigrationContinuationInstruction = instruction
            ?? orchestration?.chatMessages.last(where: { $0.role == .user && $0.sessionOrigin == nil })?.text
            ?? ""
        guard let orchestration, orchestration.state.settings.confirmsYesNoAutomatically,
              orchestration.state.settings.mode == .steer,
              let accountID = orchestration.state.settings.orchestratorAccountID,
              let model = orchestration.state.settings.modelStrategy.selection,
              !model.model.localizedCaseInsensitiveContains("claude"),
              accountController.accounts.contains(where: {
                  $0.id == accountID && $0.status.permitsSessionCreation && $0.usageProvider != .deepseek
              }) else {
            requestBulkRuntimeSwitch(preselect: ids, provider: .codex)
            return
        }
        let target = SessionRuntimeTarget(
            provider: .codex, accountID: accountID, model: model.model,
            reasoningEffort: model.reasoningEffort ?? "xhigh",
        )
        Task { await moveClaudeSessionsToCodex(ids, target: target, orchestration: orchestration) }
    }

    private func moveClaudeSessionsToCodex(
        _ ids: Set<SessionID>, target: SessionRuntimeTarget, orchestration: OrchestrationController,
    ) async {
        await orchestration.noteInChat(
            "YOLO: Übernahme von \(ids.count) Claude-Sessions über den gewählten Codex-Account "
                + "mit \(target.model)/\(target.reasoningEffort ?? "xhigh") gestartet. "
                + "Der vollständige Kontext wird zuerst gesichert.", visible: true,
        )
        await switchSessions(Array(ids), to: target, keepsOwnAccount: false) { result in
            Task { await orchestration.noteInChat(result, visible: true) }
        }
        claudeMigrationContinuationInstruction = ""
    }

    /// Exact ID or unique title only; a model-generated ambiguous reference must not pick a random writer.
    private func requestedClaudeMigrationSessions(_ reference: String?) throws -> Set<SessionID> {
        let open = workspaceSessions.filter { $0.isClaudeSession && workspaceTiles.isVisible($0.id) }
        let text = reference?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "alle"
        if ["alle", "all", "sämtliche", "alle offenen", "all open"].contains(text) {
            return Set(open.map(\.id))
        }
        let matches = open.filter {
            $0.id.rawValue.uuidString.lowercased() == text || $0.threadID?.lowercased() == text
                || "\($0.project) · \($0.session)".lowercased() == text
                || $0.session.lowercased() == text || $0.project.lowercased() == text
        }
        guard matches.count == 1 else {
            throw ClaudeMigrationError(
                "Die Claude-Session ist nicht eindeutig. Bitte Projekt und Sessiontitel oder die Kachel-ID angeben.",
            )
        }
        return Set(matches.map(\.id))
    }
}
