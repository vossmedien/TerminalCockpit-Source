import AntigravityAdapter
import CoreDomain
import Foundation
import PersistenceAPI
import TerminalAPI

/// Tiles whose running `agy` was launched in this app run with a start prompt. A restart or a restored
/// process starts without it, so the set is process-local and a restore removes its tile.
@MainActor
enum AntigravityStartPrompts {
    static var carried: Set<SessionID> = []
}

/// Builds the `agy` launch of a new tile; replaced in tests, where no `agy` is installed.
typealias AntigravityLaunchConfiguring = @MainActor (AntigravitySessionChoice, URL, String?, SessionID) async throws
    -> TerminalLaunchConfiguration

extension CockpitRootView {
    static func antigravityLaunchConfiguration(
        _ choice: AntigravitySessionChoice, directory: URL, initialPrompt: String?, tileID: SessionID,
    ) async throws -> TerminalLaunchConfiguration {
        try await AntigravitySessionSupport.configuration(
            accountID: choice.accountID, directory: directory, model: choice.model, effort: choice.effort,
            conversationID: nil, permissions: choice.permissions, initialPrompt: initialPrompt, tileID: tileID,
        )
    }

    /// Starts a Google AI / Antigravity CLI session in a new tile from the new-session sheet.
    func startAntigravitySession(_ choice: AntigravitySessionChoice) {
        let directory = SessionWorkingDirectoryPath.canonicalURL(choice.workingDirectory)
        guard let project = sessionProject(for: directory) else {
            showSessionErrorMessage(String(
                localized: "Das Startverzeichnis gehört zu keinem registrierten Projekt.",
                bundle: .main,
            ))
            return
        }
        let staged = choice.agentMode != .standard
            ? (mode: choice.agentMode, skipInterview: choice.skipInterview)
            : CockpitSessionAgentModes.shared.takeDirectStart(accountID: choice.accountID)
        Task {
            do {
                if let staged {
                    let modeChoice = AntigravityModeSessionChoice(
                        accountID: choice.accountID, model: choice.model, effort: choice.effort,
                        permissions: choice.permissions, workingDirectory: choice.workingDirectory,
                        agentMode: staged.mode, skipInterview: staged.skipInterview,
                    )
                    _ = try await launchAntigravityModeSession(modeChoice, directory: directory, project: project)
                } else {
                    _ = try await launchAntigravitySession(choice, directory: directory, project: project)
                }
            } catch {
                showSessionError(error)
            }
        }
    }

    func launchAntigravitySession(
        _ choice: AntigravitySessionChoice,
        directory: URL,
        project: PersistedProject,
        focuses: Bool = true,
        initialPrompt: String? = nil,
        reservedSessionID: SessionID? = nil,
        authorizeLaunch: (@MainActor () throws -> Void)? = nil,
        authorizeAsyncLaunch: (@MainActor @Sendable () async throws -> Void)? = nil,
        configure: AntigravityLaunchConfiguring = CockpitRootView.antigravityLaunchConfiguration,
    ) async throws -> SessionID {
        let tileID = reservedSessionID ?? SessionID()
        // A planned worker's authorization requires this window to own the reserved tile, as for Claude,
        // OpenCode and Codex; without the claim every start ended in `conflictingIntent` (TC#311).
        _ = try reservedSessionID.map { try claimReservedWorkerID($0) }
        var installed = false
        defer {
            if !installed {
                windowRegistry.release(tileID, for: currentWindowID)
            }
        }
        let title = "Google AI · \(AntigravitySessionSupport.title(for: choice.model))"
        let configuration = try await configure(choice, directory, initialPrompt, tileID)
        try authorizeLaunch?()
        try await authorizeAsyncLaunch?()
        let session = WorkspaceSession(
            id: tileID,
            threadID: nil,
            projectID: project.id,
            accountID: choice.accountID,
            project: project.name,
            session: title,
            account: AntigravitySessionSupport.alias(of: choice.accountID),
            model: choice.model,
            reasoning: choice.effort,
            permissions: choice.permissions,
            path: directory.path,
            activity: .starting,
            transcript: [.init(text: "$ agy --model \(choice.model)", tone: .accent)],
            provider: .antigravity,
        )
        try await installAntigravitySession(session, configuration: configuration, focuses: focuses)
        installed = true
        // A relaunch of the same tile without a prompt (`CockpitWorkerRecovery.relaunch`) ends the mark.
        if initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            AntigravityStartPrompts.carried.insert(tileID)
        } else {
            AntigravityStartPrompts.carried.remove(tileID)
        }
        return tileID
    }

    func launchPlannedAntigravity(
        _ choice: AntigravitySessionChoice, project: PersistedProject, tile: SessionID, initialPrompt: String? = nil,
        auth: (@MainActor () throws -> Void, (@MainActor @Sendable () async throws -> Void)?),
        configure: AntigravityLaunchConfiguring = CockpitRootView.antigravityLaunchConfiguration,
    ) async throws -> SessionID {
        try await launchAntigravitySession(
            choice, directory: URL(fileURLWithPath: choice.workingDirectory), project: project, focuses: false,
            initialPrompt: initialPrompt, reservedSessionID: tile, authorizeLaunch: auth.0,
            authorizeAsyncLaunch: auth.1, configure: configure,
        )
    }

    func launchAntigravityModeSession(
        _ choice: AntigravityModeSessionChoice, directory: URL, project: PersistedProject,
        focuses: Bool = true, initialPrompt: String? = nil, reservedSessionID: SessionID? = nil,
        authorizeLaunch: (@MainActor () throws -> Void)? = nil,
        authorizeAsyncLaunch: (@MainActor @Sendable () async throws -> Void)? = nil,
    ) async throws -> SessionID {
        let tile = try await launchAntigravitySession(
            choice.baseChoice, directory: directory, project: project, focuses: focuses,
            initialPrompt: initialPrompt, reservedSessionID: reservedSessionID,
            authorizeLaunch: authorizeLaunch, authorizeAsyncLaunch: authorizeAsyncLaunch,
            configure: { _, url, prompt, id in
                try await AntigravitySessionSupport.modeConfiguration(
                    choice, directory: url, initialPrompt: prompt, tileID: id,
                )
            },
        )
        CockpitSessionAgentModes.shared.set(choice.agentMode, for: tile)
        if choice.agentMode == .goal, let prompt = initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
           !prompt.isEmpty {
            CockpitSessionAgentModes.shared.setActiveGoal(prompt, for: tile)
        }
        return tile
    }

    func launchPlannedAntigravityMode(
        _ choice: AntigravityModeSessionChoice, project: PersistedProject, tile: SessionID,
        initialPrompt: String? = nil,
        auth: (@MainActor () throws -> Void, (@MainActor @Sendable () async throws -> Void)?),
    ) async throws -> SessionID {
        try await launchAntigravityModeSession(
            choice, directory: URL(fileURLWithPath: choice.workingDirectory), project: project,
            focuses: false, initialPrompt: initialPrompt, reservedSessionID: tile,
            authorizeLaunch: auth.0, authorizeAsyncLaunch: auth.1,
        )
    }

    private func installAntigravitySession(
        _ session: WorkspaceSession,
        configuration: TerminalLaunchConfiguration,
        focuses: Bool,
    ) async throws {
        guard windowRegistry.claim(session.id, for: currentWindowID) else {
            throw SessionCommandUIError.sessionOwnedByAnotherWindow
        }
        guard let runtime = runtimeStore.add(session) else {
            windowRegistry.release(session.id, for: currentWindowID)
            throw SessionCommandUIError.runtimeUnavailable
        }
        let previousTiles = workspaceTiles
        do {
            try await runtime.replaceDescriptor(session, configuration: configuration)
            workspaceSessions.append(session)
            workspaceTiles.addVisible(session)
            guard await persistSessionsAndTiles() else {
                throw SessionCommandUIError.persistenceUnavailable
            }
            SessionGridCreationArrangement.shared.created(session, previousTiles: previousTiles)
        } catch {
            workspaceTiles = previousTiles
            workspaceSessions.removeAll { $0.id == session.id }
            await runtime.shutdown()
            runtimeStore.remove(session.id)
            windowRegistry.release(session.id, for: currentWindowID)
            throw error
        }
        if focuses {
            focus(session)
        }
    }

    func restoreAntigravitySession(
        _ session: WorkspaceSession,
        focusAfterRestore: Bool,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)? = nil,
    ) async {
        guard stillWanted?(session) ?? true, CockpitGlobalStopPolicy.shared.workPermit() != nil,
              let runtime = runtimeStore.runtime(for: session.id) ?? runtimeStore.materialize(session),
              !runtime.lifecycle.isRunning else { return }
        // The restored `agy` starts without the start prompt; a brief still open has to be typed.
        AntigravityStartPrompts.carried.remove(session.id)
        do {
            let configuration = try await AntigravitySessionSupport.configuration(
                accountID: session.accountID,
                directory: URL(fileURLWithPath: session.path),
                model: session.model,
                effort: session.reasoning,
                conversationID: session.threadID,
                permissions: session.permissions,
                tileID: session.id,
            )
            try await runtime.replaceDescriptor(session, configuration: configuration)
            if focusAfterRestore {
                focus(session)
            }
        } catch {
            guard stillWanted?(session) ?? true else { return }
            await handleRestorationOutcome(
                .failed(.restoreFailure(for: error)),
                for: session,
                focusAfterRestore: focusAfterRestore,
            )
        }
    }
}

extension CockpitRootView {
    /// The brief reaches the worker exactly once: OpenCode and Antigravity took it as their start
    /// prompt (`openCodeBrief` in `performWorkerHandoff`), every other provider gets it typed. An
    /// Antigravity tile counts only while its running `agy` is the one launched with that prompt in this
    /// app run (`AntigravityStartPrompts`); a tile restored without it gets the brief typed.
    func deliverWorkerBrief(
        _ record: NativeInstructionRecord, tile: SessionID, providerIdentifier: String, goal: String?,
    ) async {
        if providerIdentifier == WorkerProvider.opencode.rawValue {
            await submitOpenCodeBrief(record, tile: tile, goal: goal)
        } else if providerIdentifier == WorkerProvider.antigravity.rawValue,
                  AntigravityStartPrompts.carried.contains(tile) {
            await submitAntigravityBrief(record)
        } else {
            CockpitWorkerLinks.shared.queueNativeInstruction(record)
        }
    }

    /// `agy` took the worker brief as its start prompt (`--prompt-interactive`), so the journal records it
    /// submitted instead of queueing it for typing a second time. No transcript reader exists for `agy`
    /// yet, so the record stays submitted, like the runtime-switch package Antigravity takes at launch.
    func submitAntigravityBrief(_ record: NativeInstructionRecord) async {
        let journal = NativeInstructionJournal.shared, intentID = record.receipt.intentID
        guard record.receipt.phase == .waiting else { return }
        do {
            try await journal.transition(intentID, to: .sending)
            try await journal.transition(
                intentID, to: .submitted, detail: "Als Startprompt an Antigravity (agy) übergeben; Annahme offen.",
            )
        } catch {
            CockpitOrchestrationLog.logger.notice("antigravity brief not recorded: \(intentID, privacy: .public)")
        }
    }
}
