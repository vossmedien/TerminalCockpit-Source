import CoreDomain
import Foundation
import TerminalAPI

extension WorkspaceSessionRuntime {
    func shutdown() async {
        if let attachedOwnerID {
            detach(ownerID: attachedOwnerID)
        }
        // Quitting the app leaves a hosted process running (ADR 0028); a closed window ends it.
        guard !CockpitRunningSessionMemory.isTerminating || lifecycle.persistenceKey == nil else { return }
        try? await lifecycle.stop(gracePeriod: .milliseconds(300), forcePeriod: .seconds(1))
    }

    /// What the tile's terminal asks the Cockpit: whether the account may start work, where
    /// dropped files go, whether a Return addresses the coordinator, and where the input box is.
    func installTerminalHooks() {
        lifecycle.workInputRestriction = { [weak self] in
            if CockpitGlobalStopPolicy.shared.isStopped {
                return String(localized: "Alle Aktionen sind gestoppt. Starts ausdrücklich freigeben.", bundle: .main)
            }
            return self.flatMap { CockpitAccountWorkReserve.shared.blocked[$0.accountID] }
        }
        lifecycle.setDraftPasteFeedbackHandler { [weak self] message in
            guard let self else { return }
            CockpitAccountWorkReserve.shared.inputFeedback[sessionID] = message
        }
        lifecycle.setFileDropHandler { [weak self] urls, images in
            self?.acceptTerminalDrop(urls: urls, images: images) ?? false
        }
        lifecycle.setSubmitInterceptor { [weak self] typed in
            self?.routeOrchestratorMention(typed: typed) ?? false
        }
        lifecycle.setSubmitRestriction { [weak self] typed in
            guard let self else { return nil }
            return CockpitOrchestratorMentions.submitRestriction?(sessionID, typed)
        }
        lifecycle.setInputEditGate { [weak self] caret in
            guard let self else { return nil }
            // DeepSeek accounts count as Codex here: both run the Codex CLI with the same keys.
            let provider = RuntimeProviderCatalog.provider(of: accountID, deepSeekAccountIDs: [])
            return TerminalInputEditGate.context(
                for: caret, sessionID: sessionID, profile: RuntimeProviderCatalog.inputEditing(for: provider),
            )
        }
    }
}
