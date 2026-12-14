import SwiftUI

/// The toolbar bell (TC#127, concept in `docs/concepts/tc127-notification-switch`): one click switches
/// the Mac's notifications on or off; its menu holds both targets and the way into the inbox.
struct NotificationTargetsToolbarButton: View {
    let openInbox: () -> Void
    let inboxEnabled: Bool
    @State private var targets = CockpitNotificationTargets.shared

    var body: some View {
        Menu {
            notificationActions
        } label: {
            Label(macStatus, systemImage: targets.mac ? "bell" : "bell.slash")
        } primaryAction: {
            toggleMac()
        }
        .tint(targets.mac ? nil : .orange)
        .help(macHint)
        .accessibilityRepresentation {
            HStack {
                Button(macStatus, action: toggleMac)
                    .accessibilityLabel(macStatus)
                    .accessibilityHint(macHint)
                    .accessibilityIdentifier("notifications.mac-toggle")
                Menu(String(localized: "Mitteilungsoptionen", bundle: .main)) {
                    notificationActions
                }
                .accessibilityLabel(String(localized: "Mitteilungsoptionen", bundle: .main))
                .accessibilityHint(String(localized: "Ziele ändern oder Mitteilungszentrale öffnen", bundle: .main))
            }
            .accessibilityElement(children: .contain)
        }
    }

    private var macStatus: String {
        targets.mac ? String(localized: "Mitteilungen am Mac an", bundle: .main)
            : String(localized: "Mitteilungen am Mac aus", bundle: .main)
    }

    private var macHint: String {
        targets.mac ? String(localized: "Klick schaltet die Mitteilungen am Mac aus", bundle: .main)
            : String(localized: "Klick schaltet die Mitteilungen am Mac wieder an", bundle: .main)
    }

    private func toggleMac() {
        targets.setMac(!targets.mac)
    }

    @ViewBuilder
    private var notificationActions: some View {
        NotificationTargetToggles(targets: targets)
        Divider()
        Button(String(localized: "Mitteilungszentrale öffnen", bundle: .main), action: openInbox)
            .disabled(!inboxEnabled)
    }
}

/// "Mitteilungen" in the settings: the same two switches as the toolbar menu.
struct NotificationTargetsSettingsSection: View {
    @State private var targets = CockpitNotificationTargets.shared

    var body: some View {
        Section(String(localized: "Mitteilungen", bundle: .main)) {
            NotificationTargetToggles(targets: targets)
            Text(String(
                localized: """
                Aus am Mac entfernt auch schon gezeigte Cockpit-Mitteilungen. Aus am iPhone bleiben Rückfragen \
                in der App, klingeln aber nicht. Eingang, Rückfragen im Fenster und API bleiben unverändert.
                """,
                bundle: .main,
            ))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

private struct NotificationTargetToggles: View {
    let targets: CockpitNotificationTargets

    var body: some View {
        Toggle(
            String(localized: "Mitteilungen am Mac", bundle: .main),
            isOn: Binding(get: { targets.mac }, set: { targets.setMac($0) }),
        )
        .accessibilityIdentifier("notifications.mac-enabled")
        Toggle(
            String(localized: "Mitteilungen auf dem iPhone", bundle: .main),
            isOn: Binding(get: { targets.phone }, set: { targets.setPhone($0) }),
        )
        .accessibilityIdentifier("notifications.iphone-enabled")
    }
}
