import AccountFeature
import CockpitInboxFeature
import CodexAPI
import CoreDomain
import DesignSystem
import Diagnostics
import ModelFeature
import OrchestrationFeature
import PersistenceAPI
import SessionFeature
import SwiftUI
import TerminalAPI
import UsageFeature
import VoiceInputFeature

public struct CockpitRootView: View {
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.appearsActive) var appearsActive
    @Environment(\.workflowDocumentReader) var workflowDocumentReader
    @SceneStorage("cockpit.sidebar.mode") var sidebarModeRaw = SidebarPresentationMode.expanded.rawValue
    @SceneStorage("cockpit.window.id") var windowIDRaw = UUID().uuidString
    @AppStorage("cockpit.project.preferred-ide-path") var preferredIDEPath = ""
    @AppStorage("cockpit.sessions.default-full-access") var defaultsToFullAccess = false
    @AppStorage("cockpit.ui.scale") var uiScaleRaw = CockpitUIScale.system.rawValue
    @AppStorage("cockpit.terminal.font-size") var terminalFontSize = Double(
        CockpitTypography.defaultTerminalFontSize,
    )
    @AppStorage("cockpit.voice.locale") var preferredVoiceLocaleIdentifier = ""
    @AppStorage("cockpit.voice.precise-local") var usesPreciseLocalTranscription = true
    @AppStorage("cockpit.voice.custom-terms") var voiceCustomTerms = ""
    @AppStorage(VoiceInputSettingsSection.liveTypingKey) var typesDictationLive = true
    @State var liveDictation = LiveDictationTyper()
    @State var focusedSessionID: UUID?
    @State var measuredWindowWidth: CGFloat?
    @State var subagentViewer = SubagentViewerPresenter()
    @State var questionCenter = CockpitQuestionCenter()
    @State var viewTileLayouts = CockpitViewTileLayouts.load()
    @State var focusedOwnerID: UUID?
    @State var registeredWindowID: UUID?
    @State var selectedSessionID: UUID?
    @State var gridReturn = SessionGridReturnStore()
    @State var sessionTileLayouts: [UUID: SessionTileLayoutPreference] = [:]
    @State var searchText = ""
    @State var sessionActivityFilterRaw =
        SessionActivitySelection.standard.rawValue
    @State var destination = SidebarDestination.allProjects
    @State var showsSettings = false
    @State var showsProblemReport = false
    @State var showsBoardCapture = false
    @State var showsWorkflowImport = false
    @State var workflowImportNotice: String?
    @State var pendingStartPreflight: PendingStartPreflight?
    @State var pendingStartPreflightOpen: PendingStartPreflightOpen?
    @State var showsUsage = false
    @State var showsResources = false
    @State var showsSessionHistory = false
    @State var historySummary: CockpitHistorySummaryController?
    @State var historyMessages = CockpitHistoryMessages()
    @State var recentWorkspace = CockpitRecentWorkspace()
    @State var sessionBranches = CockpitSessionBranchComposition.make()
    @State var resourceController: CockpitResourceController?
    @State var showsAccounts = false
    @State var showsOrchestration = false
    @State var showsOrchestrationDashboard = false
    @State var showsJevActivity = false
    @State var showsQuickChat = false
    @State var orchestrationTerminal: WorkspaceSessionRuntime?
    @State var orchestrationTerminalOwner = UUID()
    @State var showsCommandPalette = false
    @State var automationSection: CockpitAutomationPanel.Section?
    @State var pendingScheduledTarget: ScheduledTargetPresentation?
    @State var pendingProjectLeadChat: CockpitProjectLeadChatTarget?
    @State var opensAccountsAfterParentDismissal = false
    @State var requestedAccountSystemCheckID: AccountID?
    @State var commandSessionPicker: WorkspaceSession?
    @State var projectSessionBrowser: PersistedProject?
    @State var isDropTargeted = false
    @State var projectNotice: ProjectNotice?
    @State var editedProject: PersistedProject?
    @State var pendingRemoval: PersistedProject?
    @State var persistenceController: CockpitPersistenceController
    @State var projectController: CockpitProjectController
    @State var runtimeStore: WorkspaceSessionRuntimeStore
    @State var sessionCatalogController: WorkspaceSessionCatalogController
    @State var accountController: AccountManagementController
    @State var usageController: UsageOverviewController
    @State var modelCatalogController: ModelCatalogController
    @State var voiceInputController: VoiceInputController
    var workspaceSessions: [WorkspaceSession] {
        get { windowRegistry.workspaceSessions }
        nonmutating set {
            // Secondary restoration cannot replace the live app-owned session bindings.
            guard isPrimaryWindow || windowRegistry.registeredWindowIDs.isEmpty else { return }
            windowRegistry.replaceHotSessions(newValue)
        }
    }

    /// Hot and archived sessions: for every path that persists, prunes, sweeps or reopens by absence.
    var allWorkspaceSessions: [WorkspaceSession] {
        windowRegistry.allWorkspaceSessions
    }

    /// A tile that becomes visible brings its archived session back hot, whatever path reopened it.
    @State var workspaceTiles = WorkspaceTileCollection() {
        didSet { windowRegistry.unarchiveVisible(in: workspaceTiles) }
    }

    @State var pendingSessionOpen: PendingSessionOpen?
    @State var pendingImportedSessionOpen: PendingImportedSessionOpen?
    @State var pendingImportedSessionRestore: WorkspaceSession?
    @State var pendingSessionRename: PendingSessionRename?
    @State var pendingSessionArchive: PendingSessionArchive?
    @State var archivedSessionRecoveryController = ArchivedSessionRecoveryController()
    @State var showsBulkRuntimeSwitch = false
    @State var globalStopController: CockpitGlobalStopController?
    /// A lab drives the OpenCode stop paths against its own temporary account home; nil in the app.
    @ObservationIgnored var openCodeHomeOverride: URL?
    /// A lab feeds the recorded provider error shape instead of the CLI's export; nil in the app.
    @ObservationIgnored var openCodeTurnExportOverride: (@Sendable (String) async -> Data?)?
    @State var bulkRuntimeSelection: Set<SessionID>?
    @State var bulkRuntimeProvider: RuntimeProviderID?
    @State var claudeMigrationContinuationInstruction = ""
    @State var summarySession: WorkspaceSession?
    @State var pendingSessionGoal: SessionGoalRequest?
    @State var sessionGoalUIRevision = 0
    @State var summaries = CockpitSessionSummaries.shared
    @State var pendingSessionHandoff: PendingSessionHandoff?
    @State var pendingModelSelection: PendingModelSelection?
    @State var pendingPermissionSelection: PendingPermissionSelection?
    @State var pendingMemorySelection: PendingMemorySelection?
    @State var restoreCoordinator = WorkspaceRestoreCoordinator()
    @State var restoredWindowFrame: CGRect?
    @State var pendingRestoredFocusID: SessionID?
    @State var didBootstrapWorkspace = false
    @FocusState var searchFieldFocused: Bool

    let diagnostics: DiagnosticStore?
    let reduceMotionOverride: Bool?
    let uiScaleOverride: CockpitUIScale?
    let terminalFontSizeOverride: Double?
    let sessionCommands: SessionCommandCoordinator?
    let orchestration: OrchestrationController?
    let automation: CockpitAutomationCoordinator?
    let sessionSummaryGenerator: (any SessionSummaryGenerating)?
    let orchestrationConnector: (any OrchestrationSessionConnecting)?
    let terminalSessionFactory: TerminalSessionFactory?
    let windowRegistry: CockpitWindowRegistry
    let recoveryDecisionGate: CockpitRecoveryDecisionGate
    let startupIssue: CockpitStartupIssue?

    /// Composition before mounting preserves the runtime store and its original session bindings.
    func withInitialWorkspaceSessions(_ sessions: [WorkspaceSession]) -> Self {
        windowRegistry.replaceAllSessions(sessions)
        return self
    }

    public var body: some View {
        CockpitStallDiagnostics.rootBodies.counted(scaledContent)
            .environment(\.sessionGridReturn, gridReturn)
            .onChange(of: selectedSessionID) { _, id in gridReturn.selectionCommitted(id) }
    }
}

public extension CockpitRootView {
    init(
        persistence: (any AppPersistence)? = nil,
        diagnostics: DiagnosticStore? = nil,
        terminalSessionFactory: TerminalSessionFactory? = nil,
        sessionCatalog: SessionCatalog? = nil,
        sessionCommands: SessionCommandCoordinator? = nil,
        accountManager: (any AccountRuntimeManaging)? = nil,
        usageManager: (any UsageRuntimeManaging)? = nil,
        additionalUsageSources: [UsageSource] = [],
        modelManager: (any ModelRuntimeManaging)? = nil,
        orchestration: OrchestrationController? = nil,
        automation: CockpitAutomationCoordinator? = nil,
        sessionSummaryGenerator: (any SessionSummaryGenerating)? = nil,
        orchestrationConnector: (any OrchestrationSessionConnecting)? = nil,
        windowRegistry: CockpitWindowRegistry? = nil,
        recoveryDecisionGate: CockpitRecoveryDecisionGate? = nil,
        previousLaunchCrashed: Bool = false,
        voiceInputService: (any VoiceInputService)? = nil,
        decisionService: (any DecisionService)? = nil,
        decisionLog: (any DecisionLogging)? = nil,
        decisionKeyStatus: (@Sendable () -> Bool)? = nil,
        startupIssue: CockpitStartupIssue? = nil,
        reduceMotionOverride: Bool? = nil,
        uiScaleOverride: CockpitUIScale? = nil,
        terminalFontSizeOverride: Double? = nil,
    ) {
        self.diagnostics = CockpitStallDiagnostics.starting(with: diagnostics)
        self.reduceMotionOverride = reduceMotionOverride
        self.uiScaleOverride = uiScaleOverride
        self.terminalFontSizeOverride = terminalFontSizeOverride
        self.sessionCommands = sessionCommands
        self.orchestration = orchestration
        self.automation = automation
        // Before any coordinator call: the question loop that installs the actions starts only after restore.
        Self.configureOrchestrationExecution(orchestration)
        self.sessionSummaryGenerator = sessionSummaryGenerator
        self.orchestrationConnector = orchestrationConnector
        self.terminalSessionFactory = terminalSessionFactory
        self.windowRegistry = windowRegistry ?? CockpitWindowRegistry()
        self.recoveryDecisionGate = recoveryDecisionGate
            ?? CockpitRecoveryDecisionGate(previousLaunchCrashed: previousLaunchCrashed)
        self.startupIssue = startupIssue
        CockpitJev.shared.configure(service: decisionService, log: decisionLog, keyStatus: decisionKeyStatus)
        _persistenceController = State(
            initialValue: CockpitPersistenceController(persistence: persistence, diagnostics: diagnostics),
        )
        _projectController = State(initialValue: CockpitProjectController(persistence: persistence))
        _runtimeStore = State(
            initialValue: self.windowRegistry.sharedRuntimeStore(factory: terminalSessionFactory),
        )
        _sessionCatalogController = State(
            initialValue: WorkspaceSessionCatalogController(catalog: sessionCatalog),
        )
        _accountController = State(initialValue: AccountManagementController(manager: accountManager))
        _usageController = State(initialValue: UsageOverviewController(
            manager: usageManager, additionalSources: additionalUsageSources,
        ))
        _modelCatalogController = State(initialValue: ModelCatalogController(manager: modelManager))
        _voiceInputController = State(initialValue: VoiceInputController(service: voiceInputService))
        _selectedSessionID = State(initialValue: nil)
        _pendingSessionHandoff = State(initialValue: nil)
        _pendingModelSelection = State(initialValue: nil)
        _pendingPermissionSelection = State(initialValue: nil)
        _pendingMemorySelection = State(initialValue: nil)
        _restoredWindowFrame = State(initialValue: nil)
        _pendingRestoredFocusID = State(initialValue: nil)
        _didBootstrapWorkspace = State(initialValue: false)
    }
}

extension CockpitRootView {
    var restorePolicy: WorkspaceRestorePolicy {
        recoveryDecisionGate.restorePolicy
    }

    var effectiveReduceMotion: Bool {
        reduceMotionOverride ?? reduceMotion
    }

    var uiScale: CockpitUIScale {
        uiScaleOverride ?? CockpitUIScale(rawValue: uiScaleRaw) ?? .system
    }

    var effectiveTerminalFontSize: CGFloat {
        CockpitTypography.clampedTerminalFontSize(terminalFontSizeOverride ?? terminalFontSize)
    }

    @ViewBuilder
    var scaledContent: some View {
        if let size = uiScale.dynamicTypeSize {
            presentedContent
                .dynamicTypeSize(size)
                .environment(\.cockpitTerminalFontSize, effectiveTerminalFontSize)
                .environment(\.sessionStatusExplainer, SessionStatusExplainer(explain: statusExplanation(for:)))
        } else {
            presentedContent
                .environment(\.cockpitTerminalFontSize, effectiveTerminalFontSize)
                .environment(\.sessionStatusExplainer, SessionStatusExplainer(explain: statusExplanation(for:)))
        }
    }
}
