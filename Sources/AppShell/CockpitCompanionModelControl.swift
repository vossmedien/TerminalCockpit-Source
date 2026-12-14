import CodexAPI
import CompanionAPI
import CoreDomain
import CryptoKit
import Foundation
import ModelFeature

/// Publication state only. CompanionCommandLedger remains the durable admission/replay owner.
@MainActor
enum CockpitCompanionModelControl {
    struct Request {
        let commandID: UUID
        let binding: CompanionSessionBinding
        let choice: CompanionModelChoice
        var phase: String
        var detail: String
    }

    private static var requests: [UUID: Request] = [:]

    static func begin(_ command: CompanionCommand, detail: String) -> Bool {
        guard let binding = command.targetBinding, let change = command.modelChange else { return false }
        if let existing = requests[binding.sessionID], existing.phase == "pending" {
            return false
        }
        requests = requests.filter { $0.value.phase == "pending" || $0.value.binding.isCurrent() }
        guard requests.count < 256 || requests[binding.sessionID] != nil else { return false }
        requests[binding.sessionID] = .init(
            commandID: command.commandID, binding: binding, choice: change.choice, phase: "pending", detail: detail,
        )
        return true
    }

    static func finish(_ command: CompanionCommand, phase: String, detail: String) {
        guard let id = command.targetBinding?.sessionID, var request = requests[id],
              request.commandID == command.commandID else { return }
        request.phase = phase; request.detail = detail
        requests[id] = request
    }

    static func snapshot(
        catalog: ModelCatalogSnapshot, session: WorkspaceSession, binding: CompanionSessionBinding,
        provider: String, now: Date = Date(),
    ) -> CompanionModelControlSnapshot? {
        guard catalog.accountID == session.accountID, catalog.fetchedAt <= now else { return nil }
        return snapshot(
            models: catalogChoices(catalog), observedAt: catalog.fetchedAt, session: session,
            binding: binding, provider: provider, now: now,
        )
    }

    /// The same choice contract for a provider whose live catalog is unavailable. `observedAt` stays
    /// fixed, so the capability revision a phone saw is still valid when the Mac executes it.
    static func snapshot(
        models: [RuntimeModelChoice], observedAt: Date, session: WorkspaceSession,
        binding: CompanionSessionBinding, provider: String, now: Date = Date(),
    ) -> CompanionModelControlSnapshot? {
        guard sessionIdentityMatches(session, binding: binding, now: now), observedAt <= now,
              var result = capability(
                  models: models, observedAt: observedAt, binding: binding, provider: provider, now: now,
              )
        else { return nil }
        result.configuredChoiceID = configuredChoiceID(result.choices, session: session)
        applyRequest(&result, binding: binding, now: now)
        // A configured descriptor or successful switch is not a native inference observation.
        return result
    }

    /// Capability data alone grants no effect rights. A queued command uses a freshly validated
    /// original lease plus the model authorizer, rather than refreshing its old observation clock.
    static func capability(
        catalog: ModelCatalogSnapshot, binding: CompanionSessionBinding, provider: String, now: Date = Date(),
    ) -> CompanionModelControlSnapshot? {
        guard binding.isValid, catalog.accountID.rawValue == binding.accountID,
              catalog.fetchedAt.timeIntervalSince1970.isFinite, catalog.fetchedAt <= now else { return nil }
        return capability(
            models: catalogChoices(catalog), observedAt: catalog.fetchedAt, binding: binding,
            provider: provider, now: now,
        )
    }

    static func capability(
        models: [RuntimeModelChoice], observedAt: Date, binding: CompanionSessionBinding,
        provider: String, now: Date = Date(),
    ) -> CompanionModelControlSnapshot? {
        guard binding.isValid, observedAt <= now else { return nil }
        let choices = models.flatMap { model in
            model.efforts.compactMap { effort -> CompanionModelChoice? in
                let fields = [provider, model.id, effort]
                guard let data = try? JSONEncoder().encode(fields) else { return nil }
                let choice = CompanionModelChoice(
                    id: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                    provider: provider, model: model.id, reasoning: effort,
                )
                return CompanionModelChange(
                    capabilityRevision: "catalog", choice: choice, goalID: nil, goalCreatedAt: nil,
                ).isValid ? choice : nil
            }
        }
        var result = CompanionModelControlSnapshot(
            capabilityRevision: binding.revision, observedAt: observedAt, choices: choices,
        )
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(result) else { return nil }
        result = .init(
            capabilityRevision: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
            observedAt: observedAt, choices: choices,
        )
        return result
    }

    private static func catalogChoices(_ catalog: ModelCatalogSnapshot) -> [RuntimeModelChoice] {
        catalog.visibleModels.map {
            RuntimeModelChoice(
                id: $0.model, title: $0.displayName, efforts: $0.reasoningOptions.map(\.effort),
                defaultEffort: $0.defaultReasoningEffort, isDefault: $0.isDefault,
            )
        }
    }

    private static func sessionIdentityMatches(
        _ session: WorkspaceSession, binding: CompanionSessionBinding, now: Date,
    ) -> Bool {
        binding.isCurrent(now: now) && session.id.rawValue == binding.sessionID
            && session.projectID.rawValue == binding.projectID
            && session.accountID.rawValue == binding.accountID
            && session.effectiveHistoryAccountID.rawValue == binding.historyAccountID
            && session.threadID == binding.threadID
    }

    private static func configuredChoiceID(
        _ choices: [CompanionModelChoice], session: WorkspaceSession,
    ) -> String? {
        choices.first { $0.model == session.model && $0.reasoning == session.reasoning }?.id
    }

    private static func applyRequest(
        _ result: inout CompanionModelControlSnapshot, binding: CompanionSessionBinding, now: Date,
    ) {
        if let request = requests[binding.sessionID], sameIdentity(request.binding, binding, now: now) {
            result.requestID = request.commandID
            result.requestedChoiceID = request.choice.id
            result.phase = request.phase
            result.waitReason = request.detail
            result.applicationPoint = "Konfiguration für einen neuen Turn; tatsächliches Turnmodell separat prüfen."
        }
    }

    private static func sameIdentity(
        _ original: CompanionSessionBinding, _ current: CompanionSessionBinding, now: Date,
    ) -> Bool {
        original.isValid && current.isCurrent(now: now) && original.projectID == current.projectID
            && original.projectPath == current.projectPath && original.sessionID == current.sessionID
            && original.accountID == current.accountID && original.historyAccountID == current.historyAccountID
            && original.threadID == current.threadID && original.frontendGeneration == current.frontendGeneration
            && original.backendGeneration == current.backendGeneration && original.revision == current.revision
            && original.leadBindingID == current.leadBindingID
    }
}

extension CockpitRootView {
    func companionModelControl(
        for session: WorkspaceSession, binding: CompanionSessionBinding, now: Date = Date(),
    ) -> CompanionModelControlSnapshot? {
        guard !session.isClaudeSession else { return nil }
        let deepSeek = Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id))
        let provider = RuntimeProviderCatalog.provider(of: session.accountID, deepSeekAccountIDs: deepSeek)
        let providerTitle = RuntimeProviderCatalog.companionTitle(provider)
        if case let .available(catalog) = modelCatalogController.state(for: session.accountID) {
            return CockpitCompanionModelControl.snapshot(
                catalog: catalog, session: session, binding: binding,
                provider: providerTitle, now: now,
            )
        }
        // DeepSeek's documented fallback levels keep the phone's picker usable while the account's
        // catalog cannot be queried. Other providers without a catalog keep no choice (honest nil).
        let fallbackProvider = runtimeProvider(of: session.accountID)
        guard fallbackProvider == .deepseek else { return nil }
        let fallback = RuntimeProviderCatalog.fallbackModels(for: fallbackProvider)
        guard !fallback.isEmpty else { return nil }
        return CockpitCompanionModelControl.snapshot(
            models: fallback, observedAt: .distantPast, session: session, binding: binding,
            provider: providerTitle, now: now,
        )
    }

    func companionModelChoiceIsAvailable(
        for session: WorkspaceSession, binding: CompanionSessionBinding, change: CompanionModelChange,
    ) -> Bool {
        guard let capability = companionModelControl(for: session, binding: binding) else { return false }
        return capability.capabilityRevision == change.capabilityRevision && capability.choices.contains(change.choice)
    }
}
