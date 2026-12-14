import AntigravityAdapter
import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import ModelFeature
import PersistenceAPI
import SessionFeature
import SwiftUI

struct ModelSelectionSheet: View {
    @Environment(\.dismiss) var dismiss
    let request: PendingModelSelection
    let controller: ModelCatalogController
    let submit: (
        AccountID,
        ModelSelection,
        SessionPermissionConfiguration,
        MemoryPackConfiguration,
        SessionHandoffTurnPolicy,
        String,
        NativeAgentMode,
    ) -> Void
    let registerExternalProject: (URL) async -> PersistedProject?
    var submitClaude: ((ClaudeSessionChoice) -> Void)?
    var submitAntigravity: ((AntigravitySessionChoice) -> Void)?
    var submitTask: ((String, String?, AccountID?, UUID, SessionPlanStart) async throws -> String)?
    var submitManualTask: ((String, UUID, NewSessionManualChoice, SessionPlanStart) async throws -> String)?
    var voice: VoiceInputController?
    var dictateTask: (() -> Void)?
    @State var taskDraft = ""
    @State var advancedExpanded = false
    @State var planStart = SessionPlanStart.automatic
    @State var agentMode = NativeAgentMode.standard
    @State var skipInterview = false
    @State var automaticSelection = true
    @State var taskBusy = false
    @State var taskError: String?
    @State var taskSubmissionID = UUID()
    @State var taskUncertain = false
    @State var provider = SessionProvider.openAI
    /// A free new task starts with "Automatisch": no provider or account is bound before routing.
    @State var automaticProvider = true
    @State var claudeModel = ClaudeModelCatalog.defaultModel
    @State var claudeEffort = "high"
    @State var claudeAccountID = ClaudeSessionSupport.accountID
    @State var antigravityModel = AntigravityModelCatalog.defaultModel
    @State var antigravityEffort = AntigravitySessionSupport.defaultEffort
    @State var antigravityAccountID = AntigravityAccountStore.localAccountID
    @State var selectedModelID = ""
    @State var selectedReasoning = ""
    @State var turnPolicy = SessionHandoffTurnPolicy.waitForCompletion
    @State var permissions: SessionPermissionConfiguration
    @State var memory: MemoryPackConfiguration
    @State var selectedAccountID: AccountID
    @State var projectRootPath: String
    @State var workingDirectoryPath: String
    @State var pendingExternalDirectory: URL?
    @State var workingDirectoryMessage: String?
    @State var isRegisteringExternalProject = false
    @State var acknowledgesFullAccess = false
    @State var acknowledgesCrossAccountUse = false
    @State var usesWorktree = false
    @State var worktreeName = "session"

    init(
        request: PendingModelSelection,
        controller: ModelCatalogController,
        submit: @escaping (
            AccountID,
            ModelSelection,
            SessionPermissionConfiguration,
            MemoryPackConfiguration,
            SessionHandoffTurnPolicy,
            String,
            NativeAgentMode,
        ) -> Void,
        registerExternalProject: @escaping (URL) async -> PersistedProject?,
        submitClaude: ((ClaudeSessionChoice) -> Void)? = nil,
        submitAntigravity: ((AntigravitySessionChoice) -> Void)? = nil,
        submitTask: ((String, String?, AccountID?, UUID, SessionPlanStart) async throws -> String)? = nil,
        submitManualTask: ((String, UUID, NewSessionManualChoice, SessionPlanStart) async throws -> String)? = nil,
        voice: VoiceInputController? = nil,
        dictateTask: (() -> Void)? = nil,
    ) {
        self.request = request
        self.controller = controller
        self.submit = submit
        self.registerExternalProject = registerExternalProject
        self.submitClaude = submitClaude
        self.submitAntigravity = submitAntigravity
        self.submitTask = submitTask
        self.submitManualTask = submitManualTask
        self.voice = voice
        self.dictateTask = dictateTask
        _provider = State(initialValue: Self.taskFirstInitialProvider(for: request))
        let availableClaudeAccounts = ClaudeAccountsController.shared.accounts
        // Only an added account is preselected; without one the Claude start stays disabled.
        _claudeAccountID = State(initialValue: availableClaudeAccounts.first?.id ?? ClaudeSessionSupport.accountID)
        let availableAntigravity = AntigravityAccountsController.shared.accounts
        _antigravityAccountID = State(
            initialValue: availableAntigravity.first?.id ?? AntigravityAccountStore.localAccountID,
        )
        _permissions = State(initialValue: request.newSessionPermissions)
        // The global "--yolo by default" setting is the user's standing consent: full access
        // comes preselected with its checkbox ticked instead of asking again for every session.
        _acknowledgesFullAccess = State(initialValue: UserDefaults.cockpit.bool(
            forKey: "cockpit.sessions.default-full-access",
        ) && request.newSessionPermissions.sandboxMode == .fullAccess)
        _memory = State(initialValue: request.newSessionMemory)
        _selectedAccountID = State(initialValue: request.accountID)
        _projectRootPath = State(initialValue: request.projectRootPath)
        _workingDirectoryPath = State(initialValue: request.session.path)
        _usesWorktree = State(initialValue: request.suggestsWorktree)
        _worktreeName = State(initialValue: "session-" + Date()
            .formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
            .replacingOccurrences(of: " ", with: "-"))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if isTaskFirst {
                    taskFirstContent
                } else {
                    header
                    providerPicker
                    if provider == .claude {
                        workingDirectoryControls
                        claudeContent
                        claudeFooter
                    } else if provider == .googleAI {
                        workingDirectoryControls
                        antigravityContent
                        antigravityFooter
                    } else {
                        accountPicker
                        workingDirectoryControls
                        content
                        footer
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .cockpitResizableSheet(minWidth: 460, idealWidth: 580, minHeight: 420, idealHeight: 620)
        .task(id: selectedAccountID) {
            await controller.load(accountID: selectedAccountID)
            applyInitialSelection()
        }
        .task(id: claudeAccountID) { await controller.load(accountID: claudeAccountID) }
        .task(id: antigravityAccountID) { await controller.load(accountID: antigravityAccountID) }
        .onExitCommand {
            if !taskBusy {
                dismiss()
            }
        }
        .interactiveDismissDisabled(taskBusy)
        .onChange(of: provider) { syncAgentModeForProvider() }
        .onChange(of: agentMode) { _, newMode in syncPlanStartForAgentMode(newMode) }
        .onChange(of: voice?.phase) { _, _ in
            guard let text = voice?.consumeNewSessionTranscript(for: request.id) else { return }
            taskDraft += taskDraft.isEmpty ? text : "\n" + text
        }
        .onDisappear {
            if voice?.target == .newSessionDraft(request.id) {
                voice?.cancel()
            }
        }
        .confirmationDialog(
            String(localized: "Externen Ordner als Projekt verwenden?", bundle: .main),
            isPresented: externalDirectoryBinding,
            titleVisibility: .visible,
            presenting: pendingExternalDirectory,
        ) { directory in
            Button(String(localized: "Als Projekt verwenden", bundle: .main)) {
                Task { await register(directory) }
            }
            Button(String(localized: "Anderen Ordner auswählen", bundle: .main)) {
                pendingExternalDirectory = nil
                Task { await chooseWorkingDirectory() }
            }
            Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) {
                pendingExternalDirectory = nil
            }
        } message: { directory in
            Text(
                String(
                    localized: "\(directory.path) liegt außerhalb des aktuellen Projekts. ",
                    bundle: .main,
                )
                    + String(
                        localized: "Terminal Cockpit fügt den Ordner nur mit deiner ausdrücklichen Bestätigung hinzu ",
                        bundle: .main,
                    )
                    + String(localized: "oder wechselt zu einem bereits registrierten Projekt.", bundle: .main),
            )
        }
    }
}
