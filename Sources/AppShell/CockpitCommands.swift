import Foundation
import SwiftUI

private struct CockpitSidebarModeKey: FocusedValueKey {
    typealias Value = Binding<SidebarPresentationMode>
}

private struct CockpitCommandActionsKey: FocusedValueKey {
    typealias Value = CockpitCommandActions
}

private struct CockpitProblemReportKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}

private struct CockpitBoardCaptureKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}

private struct CockpitWorkflowImportKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}

extension FocusedValues {
    var cockpitSidebarMode: Binding<SidebarPresentationMode>? {
        get { self[CockpitSidebarModeKey.self] }
        set { self[CockpitSidebarModeKey.self] = newValue }
    }

    var cockpitCommandActions: CockpitCommandActions? {
        get { self[CockpitCommandActionsKey.self] }
        set { self[CockpitCommandActionsKey.self] = newValue }
    }

    var cockpitProblemReport: Binding<Bool>? {
        get { self[CockpitProblemReportKey.self] }
        set { self[CockpitProblemReportKey.self] = newValue }
    }

    /// The sheet "Neue Aufgabe erfassen" of the window in front.
    var cockpitBoardCapture: Binding<Bool>? {
        get { self[CockpitBoardCaptureKey.self] }
        set { self[CockpitBoardCaptureKey.self] = newValue }
    }

    /// The file panel "Workflow-Dokument einlesen" of the window in front.
    var cockpitWorkflowImport: Binding<Bool>? {
        get { self[CockpitWorkflowImportKey.self] }
        set { self[CockpitWorkflowImportKey.self] = newValue }
    }
}

public struct CockpitCommands: Commands {
    @FocusedBinding(\.cockpitSidebarMode) private var sidebarMode
    @FocusedBinding(\.cockpitProblemReport) private var showsProblemReport
    @FocusedValue(\.cockpitCommandActions) private var actions
    @FocusedBinding(\.cockpitBoardCapture) private var showsBoardCapture
    @FocusedBinding(\.cockpitWorkflowImport) private var showsWorkflowImport
    @AppStorage(ProgressInspectorSetting.key) private var showsProgress = false
    @AppStorage(LeitstandSetting.relayKey) private var leitstandRelay = ""

    public init() {}

    public var body: some Commands {
        CommandGroup(after: .newItem) {
            commandButton(.newSession)
            commandButton(.addProject)
        }
        CommandGroup(replacing: .appSettings) {
            commandButton(.showSettings)
        }
        CommandMenu("Cockpit") {
            commandButton(.showPalette)
            Divider()
            Button(String(localized: "Dashboard öffnen", bundle: .main), action: LeitstandSetting.openDashboard)
                .disabled(LeitstandSetting.relayURL(leitstandRelay) == nil)
            Button(String(localized: "Neue Aufgabe erfassen …", bundle: .main)) {
                showsBoardCapture = true
            }
            .disabled(showsBoardCapture == nil)
            Button(String(localized: "Workflow-Dokument einlesen …", bundle: .main)) {
                showsWorkflowImport = true
            }
            .disabled(showsWorkflowImport == nil)
            Divider()
            commandButton(.addProject)
            commandButton(.focusSearch)
            Divider()
            commandButton(.showAccounts)
            commandButton(.showUsage)
            commandButton(.switchSessionRuntimes)
            commandButton(.releaseHeldLaunchWork)
            Divider()
            Button(String(localized: "Problem melden …", bundle: .main)) {
                showsProblemReport = true
            }
            .keyboardShortcut("b", modifiers: [.command, .shift])
            .disabled(showsProblemReport == nil)
        }
        if showsNavigationMenu {
            CommandMenu("Navigation") {
                commandButton(.returnToOverview)
                if actions?.isVisible(.returnToOverview) != false,
                   isAnyCommandVisible(CockpitCommandID.tileCommands) {
                    Divider()
                }
                ForEach(CockpitCommandID.tileCommands) { command in
                    commandButton(command)
                }
            }
        }
        if showsSessionMenu {
            CommandMenu(String(localized: "Session", bundle: .main)) {
                commandButton(.newSession)
                commandButton(.switchSession)
                commandButton(.changeAccount)
                if isAnyCommandVisible([.dictate, .interruptSession, .clearInput, .stopLocalProcess]) {
                    Divider()
                }
                commandButton(.dictate)
                commandButton(.clearInput)
                commandButton(.interruptSession)
                commandButton(.stopLocalProcess)
                if actions?.isVisible(.closeTile) != false {
                    Divider()
                }
                commandButton(.closeTile)
                commandButton(.reopenClosedTile)
            }
        }
        CommandGroup(after: .sidebar) {
            commandButton(.toggleSidebar)
            Divider()
            sidebarButton(.expanded, command: .sidebarExpanded)
            sidebarButton(.compact, command: .sidebarCompact)
            sidebarButton(.hidden, command: .sidebarHidden)
            Divider()
            Toggle(String(localized: "Fortschritt", bundle: .main), isOn: $showsProgress)
                .keyboardShortcut("0", modifiers: [.option, .command])
        }
    }

    @ViewBuilder
    private func commandButton(_ command: CockpitCommandID) -> some View {
        if actions?.isVisible(command) != false {
            let descriptor = CockpitCommandRegistry.descriptor(for: command)
            Button(actions?.title(for: command) ?? descriptor.title) {
                actions?.perform(command)
            }
            .cockpitKeyboardShortcut(descriptor.shortcut)
            .disabled(actions?.isEnabled(command) != true)
        }
    }

    private func isAnyCommandVisible(_ commands: [CockpitCommandID]) -> Bool {
        commands.contains { actions?.isVisible($0) != false }
    }

    private var showsNavigationMenu: Bool {
        guard let actions else { return true }
        return actions.isVisible(.returnToOverview)
            || CockpitCommandID.tileCommands.contains(where: actions.isVisible)
    }

    private var showsSessionMenu: Bool {
        guard let actions else { return true }
        return [
            CockpitCommandID.newSession,
            .switchSession,
            .changeAccount,
            .dictate,
            .interruptSession,
            .clearInput,
            .stopLocalProcess,
            .closeTile,
        ].contains(where: actions.isVisible)
    }

    private func sidebarButton(_ mode: SidebarPresentationMode, command: CockpitCommandID) -> some View {
        Button {
            actions?.perform(command)
        } label: {
            if sidebarMode == mode {
                Label(mode.localizedTitle, systemImage: "checkmark")
            } else {
                Text(mode.localizedTitle)
            }
        }
        .cockpitKeyboardShortcut(CockpitCommandRegistry.descriptor(for: command).shortcut)
        .disabled(actions?.isEnabled(command) != true)
    }
}

private extension View {
    @ViewBuilder
    func cockpitKeyboardShortcut(_ shortcut: CockpitShortcut?) -> some View {
        if let shortcut {
            keyboardShortcut(shortcut.keyEquivalent, modifiers: shortcut.modifiers.eventModifiers)
        } else {
            self
        }
    }
}
