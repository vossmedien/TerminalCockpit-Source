import AppShell
import CockpitInboxFeature
import SwiftUI

struct TerminalCockpitApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var lifecycleDelegate
    @State private var loader = AppRuntimeEnvironmentLoader()
    @AppStorage(CockpitUsageMenuBarPreference.enabledKey) private var showsUsageMenuBar = true

    var body: some Scene {
        WindowGroup("Terminal Cockpit") {
            AppRuntimeRoot(loader: loader)
        }
        // Folders opened through the system go to the app delegate, not into a new window.
        .handlesExternalEvents(matching: [])
        .defaultSize(width: 1120, height: 720)
        .windowToolbarStyle(.unified)
        .commands {
            CockpitCommands()
        }
        // The account dialog owns this preference. MenuBarExtra's insertion KVO
        // must not write it back while updating the scene graph.
        MenuBarExtra(isInserted: .constant(showsUsageMenuBar)) {
            CockpitUsageMenuBarContent()
        } label: {
            CockpitUsageMenuBarLabel()
        }
        .menuBarExtraStyle(.window)
    }
}
