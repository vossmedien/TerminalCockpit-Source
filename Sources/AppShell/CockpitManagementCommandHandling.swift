import Foundation

extension CockpitRootView {
    func performManagementCommand(_ command: CockpitCommandID) {
        switch command {
        case .showAccounts:
            showsAccounts = true
        case .showUsage:
            showsUsage = true
        case .showSchedules:
            automationSection = .schedules
        case .showInbox:
            automationSection = .inbox
        case .showMail:
            automationSection = .mail
        case .switchSessionRuntimes:
            requestBulkRuntimeSwitch()
        case .releaseHeldLaunchWork:
            releaseHeldLaunchWork()
        case .showSettings:
            showsSettings = true
        default:
            break
        }
    }
}
