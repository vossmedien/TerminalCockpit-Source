import CoreDomain
import SwiftUI

extension CockpitRootView {
    @ToolbarContentBuilder
    func toolbarContent(
        effectiveMode: SidebarPresentationMode, commandSession: WorkspaceSession?,
    ) -> some CustomizableToolbarContent {
        ToolbarItem(id: "sidebar", placement: .navigation) {
            SidebarToolbarButton(preference: sidebarBinding, effectiveMode: effectiveMode)
        }
        ToolbarItem(id: "workspace-mode", placement: .navigation) {
            WorkspaceModePicker(mode: workspaceModeBinding, orchestrationAvailable: orchestration != nil)
        }
        ToolbarItem(id: "add-project") {
            ProjectToolbarButton(
                addProject: { Task { projectNotice = await projectController.chooseAndAddFolder() } },
                discoveryRoot: projectsRoot,
                existingPaths: Set(projectController.projects.map(\.canonicalPath)),
                addFolders: { urls in projectNotice = await projectController.addDroppedFolders(urls) },
            )
            .disabled(!isPrimaryWindow)
        }
        // Without it every item lines up at the leading edge, and macOS keeps `.primaryAction` items there
        // too; the actions belong at the trailing edge (30.09.2026).
        ToolbarSpacer(.flexible)
        executionToolbarItems
        notificationToolbarItems
        ToolbarItem(id: "automation") {
            automationMenu(for: commandSession)
        }
        ToolbarItem(id: "orchestration") {
            orchestrationButton
        }
        ToolbarItem(id: "quick-chat") {
            quickChatButton
        }
        utilityToolbarItems
    }

    @ToolbarContentBuilder
    private var notificationToolbarItems: some CustomizableToolbarContent {
        ToolbarItem(id: "command-palette") {
            CommandPaletteToolbarButton(showsCommandPalette: $showsCommandPalette)
        }
        ToolbarItem(id: "notification-center") {
            NotificationTargetsToolbarButton(
                openInbox: { automationSection = .inbox }, inboxEnabled: automation != nil && isPrimaryWindow,
            )
        }
    }

    @ToolbarContentBuilder
    private var executionToolbarItems: some CustomizableToolbarContent {
        ToolbarItem(id: "global-stop") {
            // Unlock resumes only the cohort recorded as running when the global stop began.
            if CockpitGlobalStopPolicy.shared.isStopped {
                Button("Sperre aufheben", systemImage: "lock.open.fill", action: releaseGlobalStop)
                    .tint(.orange)
                    .help(String(
                        localized: "Hebt die Startsperre auf und startet zuvor laufende Sessions erneut.",
                        bundle: .main,
                    ))
                    .disabled(!isPrimaryWindow || globalStopController?.isStopping == true)
                    .keyboardShortcut(".", modifiers: [.command, .shift])
            } else {
                Button("Alles stoppen", systemImage: "stop.fill") { requestGlobalStopConfirming() }
                    .tint(.red)
                    .disabled(!isPrimaryWindow || globalStopController?.isStopping == true)
                    .keyboardShortcut(".", modifiers: [.command, .shift])
            }
        }
        ToolbarItem(id: "session-control") {
            Menu {
                Button("Sessions zentral steuern", systemImage: "slider.horizontal.3") {
                    showsBulkRuntimeSwitch = true
                }
                if CockpitGlobalStopPolicy.shared.isStopped {
                    Button("Starts wieder freigeben", action: releaseGlobalStop)
                        .disabled(globalStopController?.isStopping == true)
                } else if case let count = sessionsRunningBeforeStop.count, count > 0 {
                    Button(
                        "Vor dem Stopp laufende Sessions starten (\(count))",
                        systemImage: "play.fill",
                        action: restartSessionsRunningBeforeStop,
                    )
                }
            } label: {
                if bulkRuntimeOperation.hasActivity {
                    Label(
                        bulkRuntimeOperation.summary,
                        systemImage: bulkRuntimeOperation.isRunning
                            ? "arrow.triangle.2.circlepath" : "checklist",
                    )
                } else {
                    Label("Sessionsteuerung", systemImage: "slider.horizontal.3")
                }
            }
            .disabled(!isPrimaryWindow)
        }
    }

    @ToolbarContentBuilder
    private var utilityToolbarItems: some CustomizableToolbarContent {
        ToolbarItem(id: "completions") {
            if let automation {
                CockpitInboxRegion(
                    root: self, automation: automation,
                    open: { item in item.event.source.sessionID.map(openConnectedSession) },
                    openInbox: { automationSection = .inbox },
                )
            }
        }
        ToolbarItem(id: "session-history") {
            Button(
                String(localized: "Sessionverlauf", bundle: .main),
                systemImage: "clock.arrow.circlepath",
                action: openSessionHistory,
            )
        }
        ToolbarItem(id: "more") {
            CockpitOverflowToolbarMenu(
                showsAccounts: $showsAccounts,
                showsUsage: $showsUsage,
                showsSettings: $showsSettings,
                accountsEnabled: isPrimaryWindow,
            )
        }
        ToolbarItem(id: "resources") {
            resourceButton
        }
        ToolbarItem(id: "search") {
            SessionSearchField(text: $searchText, focus: $searchFieldFocused, isEnabled: focusedSessionID == nil)
        }
    }

    private var orchestrationButton: some View {
        Button(
            String(localized: "Orchestrierung", bundle: .main),
            systemImage: "point.3.connected.trianglepath.dotted",
        ) {
            orchestrationDashboardBinding.wrappedValue = true
        }
        .disabled(orchestration == nil || !isPrimaryWindow)
        .keyboardShortcut("o", modifiers: [.command, .shift])
    }

    private var quickChatButton: some View {
        Button(String(localized: "Schnellchat", bundle: .main), systemImage: "bubble.left.and.text.bubble.right") {
            showsQuickChat = true
        }
        .disabled(orchestration == nil || !isPrimaryWindow)
        .keyboardShortcut("k", modifiers: [.command, .option])
        .help(String(localized: "Schnellchat mit dem Orchestrator öffnen (⌥⌘K)", bundle: .main))
    }

    /// The configured projects root, or the common parent folder of all projects.
    var projectsRoot: String? {
        let configured = (UserDefaults.cockpit.string(forKey: ProjectFolderCategory.rootKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return configured.isEmpty
            ? SidebarGroupingMemo.commonRoot(of: projectController.listedProjects.map(\.canonicalPath)) : configured
    }
}
