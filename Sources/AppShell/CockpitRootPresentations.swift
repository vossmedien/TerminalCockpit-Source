import AppKit
import Combine
import DesignSystem
import Foundation
import SwiftUI

extension CockpitRootView {
    var lifecycleContent: some View {
        rootContent
            .frame(
                minWidth: CockpitLayout.minimumWindowWidth,
                minHeight: CockpitLayout.minimumWindowHeight,
            )
            .task {
                registerWindow()
                await windowRegistry.prepare(currentWindowID) { await prepareAppOwnedWindow() }
            }
            .task { await refreshModelCatalogsPeriodically() }
            .task(id: isPrimaryWindow) { await runInboxProjection() }
            .onChange(of: isPrimaryWindow) { _, becamePrimary in
                startAutomationIfReady()
                // The global question/notice loop belongs to whichever window is primary now.
                // Do not tie it to a project selection: it reads every live session.
                if becamePrimary, didBootstrapWorkspace {
                    Task { await runQuestionLoop() }
                }
            }
            .onChange(of: usageAccountsInUse, initial: true) { synchronizeUsageAccounts() }
            .onChange(of: workspaceSessions.map(\.accountID)) { synchronizeUsageAccounts() }
            .onChange(of: isPrimaryWindow) { synchronizeUsageAccounts() }
            .onChange(of: isPrimaryWindow, initial: true) { configureAPIAccountNavigation() }
            .onChange(of: didBootstrapWorkspace) { startAutomationIfReady() }
            .onChange(of: sidebarModeRaw) { persistWindowLayout() }
            .onChange(of: destination) { persistWindowLayout() }
            .onChange(of: focusedSessionID) { previous, current in
                previous.map { CockpitResourceComposition.shared.noteUse(.init(rawValue: $0)) }
                current.map { CockpitResourceComposition.shared.noteUse(.init(rawValue: $0)) }
                persistWindowLayout()
            }
            .onChange(of: selectedSessionID) { previous, current in
                previous.map { CockpitResourceComposition.shared.noteUse(.init(rawValue: $0)) }
                current.map { CockpitResourceComposition.shared.noteUse(.init(rawValue: $0)) }
            }
            .onChange(of: orchestration?.liveSnapshots) { synchronizeOrchestratedModels() }
            .onChange(of: accountController.accounts) {
                Task { await synchronizeAccountWorkReserves() }
                // Claude accounts need no refresh: their catalog is local and read at each selection.
                CockpitModelRegistry.shared.refreshNow(reason: "accounts changed")
            }
            .onChange(of: usageController.rows) {
                Task { await synchronizeAccountWorkReserves() }
            }
            .onChange(of: terminalFontSize) {
                runtimeStore.setTerminalFontSize(effectiveTerminalFontSize)
            }
            .onChange(of: projectController.projects.map(\.canonicalPath)) {
                guard didBootstrapWorkspace else { return }
                loadSessionCatalogInBackground()
            }
            .onChange(of: accountController.accounts.map(\.id)) {
                guard didBootstrapWorkspace else { return }
                loadSessionCatalogInBackground()
            }
            .onChange(of: commandSessionPicker != nil) {
                guard didBootstrapWorkspace, commandSessionPicker != nil else { return }
                Task { await refreshSessionCatalog() }
            }
            .onChange(of: projectSessionBrowser != nil) {
                guard didBootstrapWorkspace, projectSessionBrowser != nil else { return }
                Task { await refreshSessionCatalog() }
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
                handleSystemEvent(.willSleep)
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                handleSystemEvent(.didWake)
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: NSApplication.didChangeScreenParametersNotification,
                ),
            ) { _ in
                handleSystemEvent(.displayConfigurationChanged)
            }
            .modifier(
                ProjectDialogsModifier(
                    editedProject: $editedProject,
                    pendingRemoval: $pendingRemoval,
                    chooseFolder: chooseFolderForProjectUpdate,
                    update: updateProject,
                    remove: removeProject,
                    removalImpact: projectRemovalImpact,
                ),
            )
            .modifier(sessionCommandDialogs)
            .onAppear {
                runtimeStore.setTerminalFontSize(effectiveTerminalFontSize)
            }
            .overlay(alignment: .bottom) {
                if voiceInputController.phase != .idle, voiceInputController.targetSessionID != nil {
                    VoiceInputBar(
                        controller: voiceInputController,
                        sessionName: voiceInputTargetSession?.session ?? String(localized: "Session", bundle: .main),
                        retry: retryVoiceInput,
                        stopAndInsert: { stopVoiceInput(deliveryAction: .insert) },
                        stopAndSend: { stopVoiceInput(deliveryAction: .send) },
                        dismiss: cancelVoiceInput,
                    )
                    .padding(CockpitSpacing.large)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(
                CockpitMotion.standard(reduceMotion: effectiveReduceMotion),
                value: voiceInputController.phase,
            )
            .modifier(VoiceDeliveryModifier(
                controller: voiceInputController, typeLive: typeLiveDictation,
                deliver: deliverVoiceTranscript, end: endLiveDictation(after:),
            ))
    }

    var workspacePresentations: some View {
        lifecycleContent
            .cockpitSheet(item: $pendingProjectLeadChat) { binding in
                projectLeadChat(binding)
            }
            .cockpitSheet(item: $pendingSessionGoal) { request in
                sessionGoalSheet(request)
            }
            .cockpitSheet(item: $automationSection) { section in
                automationPanel(section: section)
            }
            .cockpitSheet(item: $pendingScheduledTarget) { presentation in
                contextualScheduleEditor(presentation)
            }
            .cockpitSheet(item: gitReviewPresentation) { presentation in
                gitReviewSheet(presentation)
            }
            .cockpitSheet(item: $summarySession) { session in
                SessionSummarySheet(
                    session: session, summaries: summaries, targets: summaryTargets,
                    defaultTarget: summaryDefaultTarget,
                    load: loadSummaryTargets,
                    start: { target in try startSummary(session, target: target) },
                    cancel: { id in cancelSummary(session, requestID: id) },
                )
            }
            .cockpitSheet(isPresented: $showsOrchestration, onDismiss: accountsParentDidDismiss) {
                orchestrationSheet
            }
            .cockpitSheet(isPresented: recoveryDecisionBinding) {
                RecoveryDecisionSheet(
                    gate: recoveryDecisionGate, restore: chooseAutomaticRecovery, openSafely: chooseSafeRecovery,
                )
            }
            .cockpitSheet(isPresented: accountManagementBinding) {
                AccountManagementView(
                    controller: accountController,
                    requestedSystemCheckID: $requestedAccountSystemCheckID,
                    loadModels: loadRuntimeModels,
                    readCapabilities: runtimeCapabilitiesReader,
                    removalContext: accountRemovalContext,
                )
            }
            .cockpitSheet(isPresented: $showsUsage) {
                UsageOverviewPopover(controller: usageController)
            }
            .cockpitSheet(isPresented: $showsResources) {
                resourceSheet
            }
            .cockpitSheet(isPresented: $showsSettings, onDismiss: settingsDidDismiss) {
                CockpitSettingsView(
                    preferredIDEPath: $preferredIDEPath,
                    defaultsToFullAccess: $defaultsToFullAccess,
                    uiScaleRaw: $uiScaleRaw,
                    terminalFontSize: $terminalFontSize,
                    preferredVoiceLocaleIdentifier: $preferredVoiceLocaleIdentifier,
                    usesPreciseLocalTranscription: $usesPreciseLocalTranscription,
                    voiceCustomTerms: $voiceCustomTerms,
                    voiceInputController: voiceInputController,
                    accountController: accountController,
                    accountManagementEnabled: AccountManagementPresentationPolicy.allowsPresentation(
                        isPrimaryWindow: isPrimaryWindow,
                    ),
                    diagnostics: diagnostics,
                    chooseIDE: choosePreferredIDE,
                    manageAccounts: openAccountsFromSettings,
                    readCapabilities: runtimeCapabilitiesReader,
                )
            }
            .cockpitSheet(isPresented: $showsProblemReport) {
                ProblemReportSheet(exporter: diagnostics)
            }
            .cockpitSheet(item: $pendingStartPreflight) { pending in
                StartPreflightSheet(
                    input: startPreflightInput(for: pending.session),
                    onStart: {
                        pendingStartPreflight = nil
                        switch pending.resume {
                        case let .focus(recordsManualOpen):
                            focus(
                                pending.session,
                                recordsManualOpen: recordsManualOpen,
                                skipsStartPreflight: true,
                            )
                        case .openChat:
                            openChat(pending.session, skipsStartPreflight: true)
                        case .retry:
                            retryStoppedSession(for: pending.session, skipsStartPreflight: true)
                        }
                    },
                    onCancel: { pendingStartPreflight = nil },
                )
            }
            .cockpitSheet(item: $pendingStartPreflightOpen) { pending in
                StartPreflightSheet(
                    input: startPreflightInput(for: pending.request, placement: pending.placement),
                    onStart: {
                        pendingStartPreflightOpen = nil
                        executeOpen(
                            pending.request,
                            placement: pending.placement,
                            interruptCurrent: pending.interruptCurrent,
                            interruptSelected: pending.interruptSelected,
                            reviewedPermissions: pending.reviewedPermissions,
                            skipsStartPreflight: true,
                        )
                    },
                    onCancel: { pendingStartPreflightOpen = nil },
                )
            }
            .cockpitSheet(isPresented: $showsCommandPalette) {
                CommandPaletteView(
                    actions: commandActions, targets: paletteTargets, historyTargets: paletteHistoryTargets,
                    openTarget: openPaletteTarget,
                ) {
                    showsCommandPalette = false
                }
            }
            .cockpitSheet(item: $commandSessionPicker) { session in
                ProjectSessionPicker(
                    entries: sessionCatalogController.entries(for: session.path),
                    state: sessionCatalogController.state,
                    failures: sessionCatalogController.failures,
                    actions: sessionActions(for: session),
                    dismiss: { commandSessionPicker = nil },
                )
            }
            .cockpitSheet(item: $projectSessionBrowser) { project in
                ProjectSessionPicker(
                    projectName: project.name,
                    entries: sessionCatalogController.entries(for: project.canonicalPath),
                    state: sessionCatalogController.state,
                    failures: sessionCatalogController.failures,
                    actions: projectStartActions(for: project),
                    dismiss: { projectSessionBrowser = nil },
                    allowsAdvancedActions: false,
                )
            }
    }

    var accountManagementBinding: Binding<Bool> {
        Binding(
            get: {
                AccountManagementPresentationPolicy.resolvedPresentation(
                    requested: showsAccounts,
                    isPrimaryWindow: isPrimaryWindow,
                )
            },
            set: { requested in
                showsAccounts = AccountManagementPresentationPolicy.resolvedPresentation(
                    requested: requested,
                    isPrimaryWindow: isPrimaryWindow,
                )
            },
        )
    }

    func openAccountsFromSettings() {
        guard AccountManagementPresentationPolicy.allowsPresentation(isPrimaryWindow: isPrimaryWindow) else {
            return
        }
        opensAccountsAfterParentDismissal = true
        showsSettings = false
    }

    func settingsDidDismiss() {
        accountsParentDidDismiss()
    }

    func accountsParentDidDismiss() {
        guard opensAccountsAfterParentDismissal else { return }
        opensAccountsAfterParentDismissal = false
        guard AccountManagementPresentationPolicy.allowsPresentation(isPrimaryWindow: isPrimaryWindow) else {
            return
        }
        showsAccounts = true
    }
}
