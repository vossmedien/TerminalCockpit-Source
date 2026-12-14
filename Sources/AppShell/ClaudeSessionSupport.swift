import AccountRuntimeAdapter
import ClaudeCLIAdapter
import CockpitInboxFeature
import CodexRuntime
import CompanionFeature
import CoreDomain
import Foundation
import ProjectFeature
import SessionFeature
import TerminalAPI

/// Claude Code sessions run the native `claude` CLI in a tile. Their session ID is chosen up
/// front, stored as the thread ID, and resumed with `claude --resume` after a restart. They use
/// a Claude account; the coordinator supervises them through their transcript and terminal.
enum ClaudeSessionSupport {
    static let accountID = AccountID(rawValue: UUID(uuid: (
        0xC1, 0xA0, 0xDE, 0x00, 0x00, 0x00, 0x40, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
    )))
    static let accountName = "Claude Code"
    static let environmentCache = LoginShellEnvironmentCache()
    /// Workers compact at their class window (400k when the class is unknown), leads at their own window; the user's
    /// own tiles keep the model's
    /// (`CockpitCompactionWindows`).
    static let workerAutoCompactWindow = CockpitCompactionWindows.claudeWindow(isProjectLead: false, isWorker: true)
    static let leadAutoCompactWindow = CockpitCompactionWindows.claudeWindow(isProjectLead: true, isWorker: false)

    @MainActor
    static func isClaude(_ accountID: AccountID) -> Bool {
        accountID == Self.accountID || ClaudeAccountsController.shared.isAPI(accountID)
            || ClaudeAccountsController.shared.account(accountID) != nil
            // A removed account keeps its provider, so its tiles can still be switched away (TC#102).
            || ClaudeRetiredAccounts.contains(accountID)
    }

    /// The provider a session row names. A Claude model only runs in the Claude CLI, so it names
    /// its provider even when the account no longer resolves — a removed account whose folder is
    /// gone or not yet read showed a lead as "Codex/claude-opus-5-5" (TC#68).
    static func insightProvider(
        model: String, isOpenCode: Bool, isAntigravity: Bool = false, isClaude: Bool, isDeepSeek: Bool,
    ) -> String {
        if isOpenCode {
            return "OpenCode"
        }
        if isAntigravity {
            return "Antigravity"
        }
        if isClaude || isClaudeModel(model) {
            return "Claude"
        }
        return isDeepSeek ? "DeepSeek" : "Codex"
    }

    static func insightProvider(_ session: WorkspaceSession, model: String, isDeepSeek: Bool) -> String {
        switch session.provider {
        case .openCode:
            "OpenCode"
        case .antigravity:
            "Antigravity"
        case .claude:
            "Claude"
        case .deepSeek:
            "DeepSeek"
        default:
            isClaudeModel(model) ? "Claude" : (isDeepSeek ? "DeepSeek" : "Codex")
        }
    }

    /// The status reason `cockpit_sessions` shows: a tile at a removed Claude account names that
    /// reason and its way out, not only "failed" (TC#68). The key itself stays stable for filters.
    @MainActor
    static func insightStatusReason(_ session: WorkspaceSession, status: SessionStatus) -> String? {
        ClaudeRetiredAccounts.failureReason(accountID: session.accountID, failed: status == .failed)
    }

    static func isClaudeModel(_ model: String) -> Bool {
        model.lowercased().hasPrefix("claude-")
    }

    static func loginEnvironment() async -> [String: String] {
        await (try? environmentCache.snapshot().values) ?? ProcessInfo.processInfo.environment
    }

    static func title(for model: String) -> String {
        ClaudeModelOptions.title(for: model)
    }

    static func permissionMode(for permissions: SessionPermissionConfiguration) -> ClaudePermissionMode {
        permissions.requiresExplicitConsent ? .bypassPermissions : .acceptEdits
    }

    /// A new session that starts with a plan opens in Claude's plan mode; approving the plan returns
    /// it to its usual mode, so bypass is offered exactly where the session would have started in it.
    static func launchMode(for permissions: SessionPermissionConfiguration, startsInPlan: Bool)
        -> (mode: ClaudePermissionMode, offersBypass: Bool) {
        let usual = permissionMode(for: permissions)
        return startsInPlan ? (.plan, usual == .bypassPermissions) : (usual, false)
    }

    /// The account a launch uses: its configuration directory and, for an API account, its ID.
    private static func launchAccount(
        _ accountID: AccountID?, resume: Bool, tileID: SessionID?,
    ) async throws -> (apiAccountID: AccountID?, configurationDirectory: URL?) {
        let (apiAccountID, configurationDirectory, listed, retired) = await MainActor.run {
            let accounts = ClaudeAccountsController.shared
            let apiID = accountID.flatMap { accounts.isAPI($0) ? $0 : nil }
            return (
                apiID,
                accountID.flatMap { accounts.configurationDirectory(for: $0) },
                accountID.flatMap { accounts.account($0) } != nil,
                accountID.map { ClaudeRetiredAccounts.contains($0) } ?? false,
            )
        }
        // A removed account runs nothing anymore: its tile moves to an available account first (TC#102).
        guard !retired else { throw ClaudeSessionError.accountRemoved }
        // A new conversation needs an account the user added; a resume keeps its existing binding.
        guard resume || listed else { throw ClaudeSessionError.accountMissing }
        if let apiAccountID {
            try await ClaudeAccountsController.shared.requireAPIKey(apiAccountID)
            guard tileID != nil, configurationDirectory != nil else {
                throw NativeControlError("Für diese Claude-API-Session fehlt die Konto- oder Kachelbindung.")
            }
        }
        return (apiAccountID, configurationDirectory)
    }

    static func configuration(
        sessionID: UUID, resume: Bool, directory: URL, model: String, effort: String?,
        permissions: SessionPermissionConfiguration, name: String?, accountID: AccountID? = nil,
        tileID: SessionID? = nil, startsInPlan: Bool = false, isProjectLead: Bool = false, isWorker: Bool = false,
        placesWorker: Bool = false, taskClass: DelegationTaskClass? = nil,
    ) async throws -> TerminalLaunchConfiguration {
        let (apiAccountID, configurationDirectory) = try await launchAccount(accountID, resume: resume, tileID: tileID)
        let environment = await (try? environmentCache.snapshot().values) ?? ProcessInfo.processInfo.environment
        let (located, bridge) = await Task.detached(priority: .userInitiated) {
            ClaudeIsolatedConfiguration.prepare(configurationDirectory)
            ClaudeWorkspaceTrust.trust(directory, configurationDirectory: configurationDirectory)
            return (ClaudeExecutableLocator.locate(environment: environment), try? ClaudeUsageBridge.prepare())
        }.value
        guard let executable = located else { throw ClaudeSessionError.executableMissing }
        let role = await CockpitRoleInstructions.claudeText(
            isProjectLead: isProjectLead, isWorker: isWorker, directory: directory,
        )
        var request = await launchRequest(
            resume ? .resume(sessionID) : .new(sessionID), directory: directory,
            configurationDirectory: configurationDirectory, model: model, effort: effort, permissions: permissions,
            name: name, accountID: accountID, tileID: tileID, standingInstruction: SessionStandingInstruction.current,
            startsInPlan: startsInPlan && !resume, isProjectLead: isProjectLead, isWorker: isWorker,
            role: role?.text, taskClass: taskClass,
        )
        if let bridge {
            request.settings = bridge.settings
            if let original = bridge.originalCommand {
                request.extraEnvironment[ClaudeUsageBridge.originalCommandVariable] = original
            }
        }
        request.settings = ClaudeSpeedSettings.merged(request.settings, tileID: tileID?.rawValue.uuidString)
        request.settings = tileID == nil ? request.settings : ClaudeUserChannel.acceptingInbound(request.settings)
        // D2/D2b: the role file (or the compact profile) replaces the user's global rules; project rules still load.
        CockpitRoleInstructions.excludeGlobalRules(
            role, isProjectLead: isProjectLead, isWorker: isWorker, to: &request,
            configurationDirectory: configurationDirectory,
        )
        if let apiAccountID, let tileID {
            return try await ClaudeAPISessionSupport.configuration(
                request: request, executable: executable, environment: environment,
                accountID: apiAccountID, tileID: CockpitRemoteWorkers.localOnly(tileID, tileID),
            )
        }
        return try await placedConfiguration(
            request, executable: executable, environment: environment, tileID: tileID,
            worker: isWorker && !isProjectLead, placesWorker: placesWorker, fresh: !resume && !startsInPlan,
        )
    }
}

extension ClaudeSessionSupport {
    /// The local launch, placed on another Mac where the worker policy says so. A new worker's goal and a
    /// resumed process's open goal go in as its first prompt, never typed (TC#211, #284, `ClaudeStartGoal`).
    private static func placedConfiguration(
        _ request: ClaudeSessionLaunchRequest, executable: URL, environment: [String: String], tileID: SessionID?,
        worker: Bool, placesWorker: Bool, fresh: Bool,
    ) async throws -> TerminalLaunchConfiguration {
        var request = request
        request.initialPrompt = await ClaudeStartGoal.initialPrompt(
            request, tileID: tileID, fresh: fresh, worker: worker,
        )
        let local = try ClaudeCLILaunchPlanner().makeConfiguration(
            for: request, executable: executable, environment: environment,
        )
        return try await CockpitRemoteWorkers.placed(
            local, request, tileID, worker: worker, placesWorker: placesWorker,
        )
    }

    private static func addChannelInstructions(_ tile: SessionID?, to request: inout ClaudeSessionLaunchRequest) async {
        request.addSystemInstruction(ClaudeCockpitRelay.instruction)
        guard let tile else { return }
        let name = await CockpitUserChannel.name(for: tile)
        request.addSystemInstruction(ClaudeUserChannel.instruction(name: name))
    }

    /// Every Claude tile starts from this request, new or resumed: the Cockpit's instructions, the user's
    /// standing instruction and the Cockpit's tools. Only the executable and the usage bridge come later.
    static func launchRequest(
        _ start: ClaudeSessionStart, directory: URL, configurationDirectory: URL?, model: String, effort: String?,
        permissions: SessionPermissionConfiguration, name: String?, accountID: AccountID? = nil,
        tileID: SessionID? = nil, standingInstruction: String, startsInPlan: Bool = false,
        isProjectLead: Bool = false, isWorker: Bool = false, role: String? = nil,
        taskClass: DelegationTaskClass? = nil,
    ) async -> ClaudeSessionLaunchRequest {
        let launch = launchMode(for: permissions, startsInPlan: startsInPlan)
        var request = ClaudeSessionLaunchRequest(
            start: start,
            workingDirectory: directory,
            configurationDirectory: configurationDirectory,
            model: model,
            effort: effort.flatMap(ClaudeEffort.init(rawValue:)),
            permissionMode: launch.mode,
            // Claude 2.1.285 takes a new --name on --resume, so a resumed tile follows its title.
            name: name,
        )
        request.offersBypassPermissions = launch.offersBypass
        request.autoCompactWindow = CockpitCompactionWindows.claudeWindow(
            isProjectLead: isProjectLead, isWorker: isWorker, taskClass: taskClass,
        )
        let account = (accountID ?? Self.accountID).rawValue.uuidString
        identify(&request, account: account, tileID: tileID, isWorker: isWorker, isProjectLead: isProjectLead)
        SessionChecklistSetting.apply(to: &request)
        // Messages of the orchestrator and the Cockpit come on the user's behalf, never as the user (ADR 0027).
        request.addSystemInstruction(SessionUserQuestions.claudeInstruction)
        await addChannelInstructions(tileID, to: &request)
        if isProjectLead {
            applyLeadRules(to: &request, role: role)
        } else if isWorker, let role {
            // Before the snapshot check below, so a changed WORKER.md renders fresh on resume (D2b).
            request.addSystemInstruction(role)
        }
        await addStandingInstruction(standingInstruction, to: &request)
        request.mcpConfiguration = ClaudeCockpitTools.configuration(
            helper: Bundle.main.bundleURL.appending(path: "Contents/Helpers/TerminalCockpitMemoryServer"),
            inbox: DelegationInbox.standard.directory, sessionID: tileID?.rawValue.uuidString, accountID: account,
        )
        if request.mcpConfiguration != nil {
            request.allowedTools = ClaudeCockpitTools.allowedTools + request.allowedTools
        }
        if isProjectLead {
            request.allowedTools += leadReadRules(project: directory)
        }
        // A runtime switch hands over through the tile's own private package outside its working directory.
        if let tileID {
            request.allowedTools.append(RuntimeSessionFiles.claudeReadRule(for: tileID))
        }
        return request
    }

    /// Lead-only read rules outside the working directory (iPhone pictures, denials, worker worktrees; TC#209).
    private static func leadReadRules(project: URL) -> [String] {
        // Plus workers' automatic denials and own workers' worktree reports (TC#209).
        [CompanionImageInbox.standard.claudeReadRule, ClaudePermissionRequest.journalReadRule()]
            + ClaudeLeadPermissions.workerWorktreeReadRules(project: project)
    }

    /// Tile identity and delegated-worker denial guard in the launch environment.
    private static func identify(
        _ request: inout ClaudeSessionLaunchRequest, account: String, tileID: SessionID?, isWorker: Bool,
        isProjectLead: Bool,
    ) {
        request.extraEnvironment[ClaudeUsageBridge.accountVariable] = account
        request.extraEnvironment[ClaudeUsageBridge.tileVariable] = tileID?.rawValue.uuidString
        ClaudeWorkerRemovalGuard.mark(&request, isWorker: isWorker, isProjectLead: isProjectLead)
    }

    /// Apply lead rules and lockdown on start or resume (ADR 0037); `role` overrides the fallback text.
    static func applyLeadRules(to request: inout ClaudeSessionLaunchRequest, role: String? = nil) {
        request.addSystemInstruction((role ?? CockpitRoleInstructions.leadFallback) + " " + ReplyConvention.instruction)
        ClaudeLeadPermissions.apply(to: &request)
    }
}

enum ClaudeSessionError: LocalizedError {
    case executableMissing, accountMissing, accountRemoved

    var errorDescription: String? {
        switch self {
        case .executableMissing:
            String(localized: "Claude Code ist nicht installiert (Befehl „claude“ nicht gefunden).", bundle: .main)
        case .accountMissing:
            String(
                localized: "Kein hinzugefügtes Claude-Konto gewählt. Unter Accounts ein Claude-Konto hinzufügen.",
                bundle: .main,
            )
        case .accountRemoved:
            // Tile detail and lead status show this text; it names the reason and the existing ways out (TC#68).
            String(localized: "Konto entfernt: Das Claude-Konto dieser Session gibt es nicht mehr.", bundle: .main)
                + " " + ClaudeRetiredAccounts.removedNextStep
        }
    }
}
