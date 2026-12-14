import Foundation

enum CockpitCommandCategory: String, CaseIterable, Sendable {
    case workspace = "Workspace"
    case session = "Session"
    case navigation = "Navigation"
    case presentation = "Darstellung"
    case management = "Verwaltung"

    var localizedTitle: String {
        switch self {
        case .workspace: String(localized: "Workspace", bundle: .main)
        case .session: String(localized: "Session", bundle: .main)
        case .navigation: String(localized: "Navigation", bundle: .main)
        case .presentation: String(localized: "Darstellung", bundle: .main)
        case .management: String(localized: "Verwaltung", bundle: .main)
        }
    }
}

enum CockpitCommandID: String, CaseIterable, Identifiable, Sendable {
    case showPalette
    case focusSearch
    case addProject
    case newSession
    case switchSession
    case changeAccount
    case interruptSession
    case clearInput
    case stopLocalProcess
    case closeTile
    case reopenClosedTile
    case dictate
    case returnToOverview
    case showAccounts
    case showUsage
    case showSchedules
    case scheduleSessionAction
    case showInbox
    case showMail
    case switchSessionRuntimes
    case releaseHeldLaunchWork
    case showSettings
    case toggleSidebar
    case sidebarExpanded
    case sidebarCompact
    case sidebarHidden
    case focusTile1
    case focusTile2
    case focusTile3
    case focusTile4
    case focusTile5
    case focusTile6
    case focusTile7
    case focusTile8
    case focusTile9

    var id: String {
        rawValue
    }

    var tileIndex: Int? {
        Self.tileCommands.firstIndex(of: self)
    }

    static let tileCommands: [Self] = [
        .focusTile1, .focusTile2, .focusTile3, .focusTile4, .focusTile5,
        .focusTile6, .focusTile7, .focusTile8, .focusTile9,
    ]
}

struct CockpitCommandDescriptor: Identifiable, Sendable {
    let id: CockpitCommandID
    let title: String
    let subtitle: String
    let systemImage: String
    let category: CockpitCommandCategory
    let shortcut: CockpitShortcut?
}
