import ClaudeCLIAdapter
import CoreDomain
import Observation
import SwiftUI
import UsageFeature

/// Hands the primary window's usage data to the always-visible menu bar item.
@MainActor
@Observable
public final class CockpitUsageBridge {
    public static let shared = CockpitUsageBridge()
    private(set) var controller: UsageOverviewController?
    private(set) var observedAt = Date()
    private(set) var activeAccountIDs: Set<AccountID> = []
    /// Every account a workspace tile references, running or saved/paused. Removing an OpenCode
    /// account with such a tile would make the session fall back to another provider.
    private(set) var workspaceAccountIDs: Set<AccountID> = []
    /// Claude Code's subscription limits as its last status line reported them.
    /// Claude Code quota per account id, from each account's last status line.
    private(set) var claude: [String: ClaudeUsageSnapshot] = [:]
    private(set) var claudeAPICosts: [UUID: ClaudeAPICostSnapshot] = [:]
    @ObservationIgnored private var monitorTask: Task<Void, Never>?
    @ObservationIgnored private var claudeTask: Task<Void, Never>?
    @ObservationIgnored private var claudeUsage: [String: ClaudeUsageSnapshot] = [:]
    @ObservationIgnored private var lastClaudeUsageRead = Date.distantPast
    /// While the launch hold waits for a decision, no `claude` process starts on its own (AC-S5).
    @ObservationIgnored weak var launchGate: CockpitRecoveryDecisionGate?
    private var isReadingClaudeUsage = false

    /// `/usage` of every signed-in Claude account, every five minutes; it needs no running
    /// session and makes no model call.
    private func refreshClaudeUsageIfDue() async {
        guard !isReadingClaudeUsage, Date().timeIntervalSince(lastClaudeUsageRead) > 300 else { return }
        isReadingClaudeUsage = true
        defer { isReadingClaudeUsage = false }
        lastClaudeUsageRead = Date()
        let environment = await ClaudeSessionSupport.loginEnvironment()
        let accounts = ClaudeAccountsController.shared
        let subscriptionAccounts = accounts.accounts.filter { !$0.isAPI }
        let activeIDs = Set(subscriptionAccounts.map(\.id.rawValue.uuidString))
        claudeUsage = claudeUsage.filter { activeIDs.contains($0.key) }
        for account in subscriptionAccounts {
            if let usage = await ClaudeAuth.usage(
                configurationDirectory: accounts.configurationDirectory(for: account.id), environment: environment,
            ) {
                claudeUsage[account.id.rawValue.uuidString] = usage
            }
        }
    }

    /// The refresh button: every Codex account and Claude's `/usage` right away.
    func refreshNow() async {
        lastClaudeUsageRead = .distantPast
        async let codex: Void = controller?.refresh() ?? ()
        await refreshClaudeUsageIfDue()
        await publishClaudeUsage()
        await codex
    }

    var isRefreshing: Bool {
        controller?.isRefreshing == true || isReadingClaudeUsage
    }

    private func publishClaudeUsage() async {
        let (usage, costs) = await Task.detached(priority: .utility) {
            (ClaudeUsageBridge.readSnapshots(), ClaudeAPICostSnapshot.readLatestByAccount())
        }.value
        var snapshots = usage
        if claudeAPICosts != costs {
            claudeAPICosts = costs
        }
        let now = Date()
        if now.timeIntervalSince(observedAt) >= 60 {
            observedAt = now
        }
        for (key, value) in claudeUsage {
            snapshots[key] = snapshots[key]?.merged(with: value) ?? value
        }
        if claude != snapshots {
            claude = snapshots
        }
    }

    func attach(_ controller: UsageOverviewController) {
        guard self.controller !== controller else { return }
        self.controller = controller
        observeCreditReferences(controller)
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            await self?.launchGate?.waitUntilAutomaticWorkReleased()
            await controller.monitor()
        }
        claudeTask?.cancel()
        claudeTask = Task { [weak self] in
            // Abfrageschleife: 30 s Takt, Statuszeile billig, /usage nur bei Fälligkeit; Quoten senden keine Ereignisse.
            while !Task.isCancelled {
                // The status line values show at once; `/usage` can take a minute and runs aside.
                await self?.publishClaudeUsage()
                Task { [weak self] in
                    guard self?.launchGate?.holdsAutomaticWork != true else { return }
                    await self?.refreshClaudeUsageIfDue()
                    await self?.publishClaudeUsage()
                }
                await self?.controller?.reloadAccounts()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    func updateActiveAccounts(_ accountIDs: Set<AccountID>) {
        guard activeAccountIDs != accountIDs else { return }
        activeAccountIDs = accountIDs
    }

    func updateWorkspaceAccounts(_ accountIDs: Set<AccountID>) {
        guard workspaceAccountIDs != accountIDs else { return }
        workspaceAccountIDs = accountIDs
    }

    private func observeCreditReferences(_ controller: UsageOverviewController) {
        let rows = withObservationTracking {
            controller.rows
        } onChange: { [weak self, weak controller] in
            Task { @MainActor in
                guard let self, let controller, self.controller === controller else { return }
                self.observeCreditReferences(controller)
            }
        }
        CodexCreditRingReference.shared.record(rows, at: Date())
    }
}

/// Fixed-size rings for accounts currently used by a running session or coordinator.
public struct CockpitUsageMenuBarLabel: View {
    private let bridge = CockpitUsageBridge.shared

    public init() {}

    public var body: some View {
        HStack(spacing: 3) {
            if lines.isEmpty {
                Image(systemName: "gauge.with.dots.needle.50percent")
                    .help(String(localized: "Keine Accounts in Benutzung", bundle: .main))
            } else {
                ForEach(lines) { line in
                    SidebarUsageCircle(line: line, size: 22)
                }
            }
        }
        .fixedSize()
        .accessibilityLabel(String(localized: "Kontingente der genutzten Accounts", bundle: .main))
    }

    private var lines: [SidebarUsageLine] {
        bridge.allRows.filter { bridge.activeAccountIDs.contains($0.id) }.map { SidebarUsageLine(row: $0) }
    }
}

public struct CockpitUsageMenuBarContent: View {
    private let bridge = CockpitUsageBridge.shared

    public init() {}

    public var body: some View {
        if let controller = bridge.controller {
            UsageOverviewPopover(controller: controller, showsDone: false)
        } else {
            Text(String(localized: "Terminal Cockpit lädt die Kontingente …", bundle: .main))
                .padding()
        }
    }
}

extension CockpitRootView {
    /// Loads usage and, for the primary window, feeds the menu bar item.
    func bootstrapUsage() async {
        // Usage reads start provider CLIs (`claude`, `codex app-server`): not before the launch hold
        // is released (AC-S5). The rows list the accounts meanwhile, with their last values.
        await usageController.reloadAccounts()
        await recoveryDecisionGate.waitUntilAutomaticWorkReleased()
        await usageController.bootstrap()
        if isPrimaryWindow {
            CockpitUsageBridge.shared.launchGate = recoveryDecisionGate
            CockpitUsageBridge.shared.attach(usageController)
            synchronizeUsageAccounts()
            CockpitProviderBudgetRefresh.refresh = { [weak controller = usageController] accountID in
                await controller?.refreshAdditionalAccount(accountID)
            }
        }
    }

    var usageAccountsInUse: Set<AccountID> {
        var accounts = Set(workspaceSessions.lazy.filter {
            runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true
        }.map(\.accountID))
        if let orchestration, orchestration.state.settings.enabled, !orchestration.isPaused,
           let accountID = orchestration.state.settings.orchestratorAccountID {
            accounts.insert(accountID)
        }
        return accounts
    }

    func synchronizeUsageAccounts() {
        guard isPrimaryWindow else { return }
        CockpitUsageBridge.shared.launchGate = recoveryDecisionGate
        CockpitUsageBridge.shared.updateActiveAccounts(usageAccountsInUse)
        CockpitUsageBridge.shared.updateWorkspaceAccounts(Set(workspaceSessions.map(\.accountID)))
    }
}

#if DEBUG
    extension CockpitUsageBridge {
        /// Test seam, DEBUG builds only: seeds fresh Claude usage snapshots in memory.
        func setClaudeUsageForTesting(_ snapshots: [String: ClaudeUsageSnapshot]) {
            claude = snapshots
        }
    }
#endif
