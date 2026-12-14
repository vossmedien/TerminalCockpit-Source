import SwiftUI

public enum CockpitUsageMenuBarPreference {
    public static let enabledKey = "cockpit.usage.menu-bar-enabled"
}

struct CockpitUsageMenuBarSetting: View {
    @AppStorage(CockpitUsageMenuBarPreference.enabledKey) private var isEnabled = true

    var body: some View {
        Toggle(String(localized: "Kontingente in der Menüleiste anzeigen", bundle: .main), isOn: $isEnabled)
            .accessibilityIdentifier("usage.menu-bar-enabled")
            .help(String(localized: "Zeigt kompakte Kreise für Accounts in Benutzung.", bundle: .main))
    }
}
