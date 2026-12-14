import DesignSystem
import Foundation
import SwiftUI

/// Kontingente (artboard `Werkzeuge`): title, reload and "Fertig" in the head, one Signal card per account.
/// Shown as a sheet, a sidebar popover and in the menu bar; the menu bar window has no "Fertig".
struct UsageOverviewPopover: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var controller: UsageOverviewController
    var showsDone = true

    private let bridge = CockpitUsageBridge.shared
    private var rows: [UsageAccountRow] {
        bridge.controller === controller ? bridge.allRows : controller.rows
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if rows.isEmpty {
                ScrollView {
                    CockpitSignalEmptyState(
                        String(localized: "Keine Accounts", bundle: .main),
                        systemImage: "person.crop.circle.badge.plus",
                        message: String(localized: "Lege zuerst ein isoliertes Accountprofil an.", bundle: .main),
                    )
                    .frame(maxWidth: .infinity, minHeight: 160)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                ScrollView {
                    LazyVStack(spacing: CockpitSpacing.small) {
                        ForEach(rows) { row in
                            UsageAccountCard(row: row)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                }
            }
        }
        .foregroundStyle(CockpitSignal.paper)
        .frame(
            minWidth: 340, idealWidth: 440, maxWidth: .infinity,
            minHeight: 220, idealHeight: 480, maxHeight: .infinity,
        )
        .task { await controller.bootstrap() }
    }

    private var header: some View {
        HStack(spacing: CockpitSpacing.small) {
            Text(String(localized: "Kontingente", bundle: .main))
                .font(.cockpitSignal(.title2))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if controller.isRefreshing || bridge.isRefreshing {
                AccountBusyIndicator().accessibilityLabel(String(
                    localized: "Nutzung wird aktualisiert",
                    bundle: .main,
                ))
            }
            Button("Aktualisieren", systemImage: "arrow.clockwise") {
                Task {
                    if bridge.controller === controller {
                        await bridge.refreshNow()
                    } else {
                        await controller.refresh()
                    }
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(CockpitIconButtonStyle())
            .disabled(controller.isRefreshing || bridge.isRefreshing)
            .help(String(localized: "Alle Accounts jetzt aktualisieren", bundle: .main))
            if showsDone {
                Button(String(localized: "Fertig", bundle: .main)) { dismiss() }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, CockpitSpacing.medium)
    }
}
