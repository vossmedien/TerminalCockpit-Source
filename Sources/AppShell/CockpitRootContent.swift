import DesignSystem
import SwiftUI
import UniformTypeIdentifiers

extension CockpitRootView {
    var rootContent: some View {
        let focusedSession = workspaceSessions.first { $0.id.rawValue == focusedSessionID }
        let mode = sidebarMode.effectiveMode(
            windowWidth: measuredWindowWidth ?? .infinity,
            compactsForFocus: focusedSession.map { !isChat($0) } ?? false,
        )
        let panes = HStack(spacing: 0) {
            if mode != .hidden {
                CockpitRootSidebarRegion(root: self, mode: mode)
                    .overlay { ProjectDropOverlay(isTargeted: isDropTargeted) }
                    .dropDestination(
                        for: URL.self,
                        action: acceptDroppedProjects,
                        isTargeted: dropTargetChanged,
                    )
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            CockpitRootWorkspaceRegion(root: self)
                .disabled(!isPrimaryWindow)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        return VStack(spacing: 0) {
            panes
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            // Only update when crossing the sidebar compaction threshold or before initial measurement.
            let wasCompact = measuredWindowWidth.map { $0 < 940 }
            let isCompact = width < 940
            if wasCompact != isCompact {
                measuredWindowWidth = width
            }
        }
        .animation(CockpitMotion.standard(reduceMotion: effectiveReduceMotion), value: mode)
        .overlay(alignment: .top) { statusOverlay }
        .environment(\.scopeStop, ScopeStopActions(request: requestScopeStop, resume: resumeScope))
        .modifier(SessionProjectMovePresentation(
            projects: projectController.listedProjects, binding: projectMoveBinding, submit: submitSessionProjectMove,
        ))
        .modifier(ScopeStopPresentation(perform: performScopeStop))
        .modifier(GlobalStopConfirmationPresentation(source: .window))
        .task { configureScopeStop() }
        .reportsStallDiagnostics(counts: .init(
            projects: projectController.listedProjects.count,
            tiles: workspaceSessions.count,
            runningTiles: runningSessionIDs.count,
        ))
        .environment(\.orchestrationController, orchestration)
        .environment(\.subagentViewer, subagentViewer)
        .environment(\.sessionRuntimeControl, sessionRuntimeControl)
        .environment(\.sessionConnections, sessionConnectionNavigation)
        .environment(\.presentationRoot, presentationDocumentRoot)
        .environment(\.sessionBranchController, sessionBranches)
        .environment(\.questionDialogSubmit, QuestionDialogSubmission(submit: submitDialog))
        .environment(\.composerDictation, composerDictation)
        .environment(\.sessionEndActions, sessionEndActions)
        .overlay(alignment: .topTrailing) {
            if isPrimaryWindow {
                CockpitQuestionPopups(
                    center: questionCenter, answer: answerQuestion, open: openQuestion,
                    choose: chooseInTerminal,
                    hidesCoordinatorQuestions: showsOrchestrationDashboard || showsJevActivity || destination ==
                        .agents,
                )
                // An overlay does not inherit the environment set on the content below it.
                .environment(\.questionDialogSubmit, QuestionDialogSubmission(submit: submitDialog))
                .environment(\.composerDictation, composerDictation)
                .environment(\.sessionEndActions, sessionEndActions)
                .padding(.top, WorkspaceGridLayout.toolbarClearance)
            }
        }
        .overlay(alignment: .bottomTrailing) { bottomNotices }
        .cockpitSheet(item: $subagentViewer.target) { target in
            // A workflow run's agents open from the viewer itself.
            CockpitRootSubagentRegion(root: self, target: target)
        }
        .onReceive(NotificationCenter.default.publisher(for: CockpitExternalOpen.foldersNotification)) {
            acceptExternallyOpened($0)
        }
        .onChange(of: runningSessionIDs) { previous, current in
            recordRunningSessions(previous: previous, current: current)
        }
        .focusedSceneValue(\.cockpitSidebarMode, sidebarBinding)
        .focusedSceneValue(\.cockpitProblemReport, $showsProblemReport)
        .focusedSceneValue(\.cockpitBoardCapture, $showsBoardCapture)
        .cockpitSheet(isPresented: $showsBoardCapture) { CockpitCaptureSheet(close: { showsBoardCapture = false }) }
        .focusedSceneValue(\.cockpitWorkflowImport, $showsWorkflowImport)
        .fileImporter(
            isPresented: $showsWorkflowImport, allowedContentTypes: [.plainText], allowsMultipleSelection: false,
            onCompletion: importWorkflowDocument,
        )
        .alert(
            String(localized: "Workflow-Dokument nicht eingelesen", bundle: .main),
            isPresented: Binding(get: { workflowImportNotice != nil }, set: {
                if !$0 {
                    workflowImportNotice = nil
                }
            }),
            actions: {}, message: { Text(workflowImportNotice ?? "") },
        )
        .modifier(CockpitRootCommandRegion(root: self))
        .toolbar(removing: .title)
        .modifier(ProgressInspectorHost(
            sessions: { canvasInput(facts: sessionPresentationFacts()).sessions },
            open: { id in
                workspaceSessions.first { $0.id == id }.map(focus)
            },
        ))
        .toolbar(id: "cockpit.main") {
            CockpitRootToolbarRegion(root: self, mode: mode)
                .customizationBehavior(.reorderable)
        }
        // No `.toolbarBackground` here: SwiftUI hosts it as a view across the whole titlebar, and AppKit
        // treats that view as covering the drag area, so the window could not be moved (TC#108).
        // `CockpitWindowChrome` keeps the titlebar opaque instead.
        .onChange(of: focusedSessionID, initial: true) { _, focusedSessionID in
            if focusedSessionID != nil {
                searchFieldFocused = false
            }
        }
        .background(CockpitWindowConfigurator(
            restoredFrame: restoredWindowFrame,
            onFrameChange: windowFrameChanged,
            onWindowClose: windowDidClose,
        ))
    }
}

private extension CockpitRootView {
    var statusOverlay: some View {
        VStack(spacing: CockpitSpacing.small) {
            if !isPrimaryWindow {
                MultiwindowReadOnlyBanner()
            }
        }
        .padding(CockpitSpacing.medium)
    }

    /// Errors, hints, successes and start statuses in the bottom-right stack; both notice slots show, a
    /// newer notice no longer hides the one before it.
    var bottomNotices: some View {
        CockpitBottomNotices(
            slots: [projectNotice, projectController.notice].compactMap(\.self),
            clearSlots: clearNoticeSlots,
            starts: newSessionStartRequests,
            retry: { id in Task { await retryNewSessionBackground(id) } },
        )
    }

    func clearNoticeSlots(_ ids: Set<UUID>) {
        if let id = projectNotice?.id, ids.contains(id) {
            projectNotice = nil
        }
        if let id = projectController.notice?.id, ids.contains(id) {
            projectController.notice = nil
        }
    }

    func acceptDroppedProjects(_ urls: [URL], _: CGPoint) -> Bool {
        guard isPrimaryWindow else { return false }
        let localFolders = urls.filter { $0.isFileURL && $0.hasDirectoryPath }
        guard !localFolders.isEmpty else { return false }
        Task { projectNotice = await projectController.addDroppedFolders(localFolders) }
        return true
    }

    func acceptExternallyOpened(_ notification: Notification) {
        guard let urls = notification.userInfo?[CockpitExternalOpen.urlsKey] as? [URL] else { return }
        _ = acceptDroppedProjects(urls, .zero)
    }

    func dropTargetChanged(_ targeted: Bool) {
        isDropTargeted = targeted
    }
}
