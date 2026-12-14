import Foundation

@MainActor
struct CockpitCommandActions {
    let activeSessionName: String?
    let newSessionContextName: String?
    let visibleTileCount: Int
    let canInterruptSession: Bool
    let canStopSession: Bool
    let canDictate: Bool
    let canFocusSearch: Bool
    let canReturnToOverview: Bool
    var hasClosedTile = false
    var automationAvailable = false
    /// "Sicher öffnen" left automatic work held at launch.
    var canReleaseHeldLaunchWork = false
    let isPrimaryWindow: Bool
    let handler: (CockpitCommandID) -> Void

    func isEnabled(_ command: CockpitCommandID) -> Bool {
        switch command {
        case .showPalette, .toggleSidebar, .sidebarExpanded,
             .sidebarCompact, .sidebarHidden, .showUsage, .showSettings:
            true
        case .focusSearch:
            canFocusSearch
        case .addProject, .showAccounts, .switchSessionRuntimes:
            isPrimaryWindow
        case .showSchedules, .showInbox, .showMail, .scheduleSessionAction, .releaseHeldLaunchWork:
            automationCapability(command)
        case .newSession, .switchSession:
            isPrimaryWindow && newSessionContextName != nil
        case .changeAccount, .closeTile:
            isPrimaryWindow && activeSessionName != nil
        case .dictate:
            isPrimaryWindow && canDictate
        case .interruptSession, .clearInput, .stopLocalProcess, .reopenClosedTile:
            isPrimaryWindow && sessionCapability(command)
        case .returnToOverview:
            canReturnToOverview
        case .focusTile1, .focusTile2, .focusTile3, .focusTile4, .focusTile5,
             .focusTile6, .focusTile7, .focusTile8, .focusTile9:
            isPrimaryWindow && (command.tileIndex ?? Int.max) < visibleTileCount
        }
    }

    private func automationCapability(_ command: CockpitCommandID) -> Bool {
        guard command != .releaseHeldLaunchWork else { return isPrimaryWindow && canReleaseHeldLaunchWork }
        return isPrimaryWindow && automationAvailable
            && (command != .scheduleSessionAction || activeSessionName != nil)
    }

    private func sessionCapability(_ command: CockpitCommandID) -> Bool {
        switch command {
        // Clearing the input is typing into the running session, like an interrupt.
        case .interruptSession, .clearInput: canInterruptSession
        case .stopLocalProcess: canStopSession
        default: hasClosedTile
        }
    }

    func isVisible(_ command: CockpitCommandID) -> Bool {
        switch command {
        case .newSession, .switchSession:
            newSessionContextName != nil
        case .changeAccount, .interruptSession, .clearInput, .stopLocalProcess, .closeTile, .dictate,
             .scheduleSessionAction:
            activeSessionName != nil
        case .returnToOverview:
            canReturnToOverview
        case .focusTile1, .focusTile2, .focusTile3, .focusTile4, .focusTile5,
             .focusTile6, .focusTile7, .focusTile8, .focusTile9:
            (command.tileIndex ?? Int.max) < visibleTileCount
        default:
            true
        }
    }

    func title(for command: CockpitCommandID) -> String {
        if let inactiveTitle = inactiveTitle(for: command) {
            return inactiveTitle
        }
        guard let activeSessionName else {
            return CockpitCommandRegistry.descriptor(for: command).title
        }
        return switch command {
        case .newSession: String(localized: "Neue Session", bundle: .main)
        case .switchSession: String(localized: "Session wechseln: \(activeSessionName) …", bundle: .main)
        case .changeAccount: String(localized: "Modell/Anbieter für \(activeSessionName) wechseln …", bundle: .main)
        case .interruptSession: String(
                localized: "Aktiven Turn unterbrechen: \(activeSessionName)",
                bundle: .main,
            )
        case .stopLocalProcess: String(
                localized: "Lokalen Prozess beenden: \(activeSessionName)",
                bundle: .main,
            )
        case .closeTile: String(localized: "Beenden und schließen: \(activeSessionName)", bundle: .main)
        case .dictate: String(localized: "Diktat für \(activeSessionName) starten …", bundle: .main)
        default: CockpitCommandRegistry.descriptor(for: command).title
        }
    }

    private func inactiveTitle(for command: CockpitCommandID) -> String? {
        if command == .newSession, let newSessionContextName {
            return String(localized: "Neue Session in \(newSessionContextName)", bundle: .main)
        }
        if command == .switchSession, activeSessionName == nil, let newSessionContextName {
            return String(localized: "Thread in \(newSessionContextName) auswählen …", bundle: .main)
        }
        return nil
    }

    func matches(_ command: CockpitCommandID, query: String) -> Bool {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return CockpitCommandRegistry.matches(CockpitCommandRegistry.descriptor(for: command), query: normalized)
            || title(for: command).localizedCaseInsensitiveContains(normalized)
    }

    func perform(_ command: CockpitCommandID) {
        guard isEnabled(command) else { return }
        handler(command)
    }
}
