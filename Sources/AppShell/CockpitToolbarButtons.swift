import CockpitInboxFeature
import DesignSystem
import Foundation
import SwiftUI

struct SidebarToolbarButton: View {
    @Binding var preference: SidebarPresentationMode
    let effectiveMode: SidebarPresentationMode

    var body: some View {
        Button {
            preference = effectiveMode.next
        } label: {
            Label(
                "Seitenleiste: \(effectiveMode.localizedTitle)",
                systemImage: symbol,
            )
        }
        .toolbarActive(false)
        .help("Seitenleiste umschalten")
        .accessibilityHint("Wechselt zwischen breit, kompakt und ausgeblendet")
    }

    private var symbol: String {
        switch effectiveMode {
        case .expanded: "sidebar.left"
        case .compact: "rectangle.leadinghalf.inset.filled"
        case .hidden: "rectangle"
        }
    }
}

struct ProjectToolbarButton: View {
    let addProject: () -> Void
    var discoveryRoot: String?
    var existingPaths: Set<String> = []
    var addFolders: ([URL]) async -> Void = { _ in }
    @State private var showsDiscovery = false

    var body: some View {
        Menu {
            folderActions
        } label: {
            Label(String(localized: "Projekt hinzufügen", bundle: .main), systemImage: "plus")
        } primaryAction: {
            addProject()
        }
        .buttonStyle(.glassProminent)
        .help(String(localized: "Projektordner hinzufügen", bundle: .main))
        // A primary-action Menu labels its parent, leaving its two native controls unnamed (TC#362).
        .accessibilityRepresentation {
            HStack {
                Button(String(localized: "Projektordner hinzufügen", bundle: .main), action: addProject)
                    .accessibilityLabel(String(localized: "Projektordner hinzufügen", bundle: .main))
                    .accessibilityHint(String(localized: "Öffnet die Ordnerauswahl", bundle: .main))
                Menu(String(localized: "Optionen zum Hinzufügen von Projekten", bundle: .main)) {
                    folderActions
                }
                .accessibilityLabel(String(localized: "Optionen zum Hinzufügen von Projekten", bundle: .main))
                .accessibilityHint(String(localized: "Ordner auswählen oder Projekte übernehmen", bundle: .main))
            }
            // Contain the toolbar's title on the group instead of passing it to both controls.
            .accessibilityElement(children: .contain)
        }
        .cockpitSheet(isPresented: $showsDiscovery) {
            ProjectDiscoverySheet(root: discoveryRoot, existingPaths: existingPaths, add: addFolders)
        }
    }

    @ViewBuilder
    private var folderActions: some View {
        Button(String(localized: "Ordner auswählen …", bundle: .main), action: addProject)
        Button(String(localized: "Aus Projektordner übernehmen …", bundle: .main)) { showsDiscovery = true }
    }
}

struct UsageToolbarButton: View {
    @Binding var showsUsage: Bool

    var body: some View {
        Button(String(localized: "Nutzung", bundle: .main), systemImage: "gauge.with.dots.needle.50percent") {
            showsUsage.toggle()
        }
        .toolbarActive(showsUsage)
        .help(String(localized: "Nutzungsübersicht öffnen", bundle: .main))
        .accessibilityLabel(String(localized: "Nutzung anzeigen", bundle: .main))
        .accessibilityHint(String(
            localized: "Zeigt Quelle, Aktualität und verbleibende Nutzung pro Account",
            bundle: .main,
        ))
    }
}

struct AccountToolbarButton: View {
    @Binding var showsAccounts: Bool

    var body: some View {
        Button("Accounts", systemImage: "person.2") {
            showsAccounts.toggle()
        }
        .toolbarActive(showsAccounts)
        .help("Isolierte Codex-Accounts verwalten")
    }
}

struct SettingsToolbarButton: View {
    @Binding var isPresented: Bool

    var body: some View {
        Button(String(localized: "Einstellungen", bundle: .main), systemImage: "gearshape") {
            isPresented.toggle()
        }
        .toolbarActive(isPresented)
        .help(String(localized: "Einstellungen öffnen", bundle: .main))
        .accessibilityHint(String(
            localized: "Öffnet UI-Textgröße, Terminal-Schrift und Fensteroptionen",
            bundle: .main,
        ))
    }
}

struct CommandPaletteToolbarButton: View {
    @Binding var showsCommandPalette: Bool

    var body: some View {
        Button("Befehle", systemImage: "command") {
            showsCommandPalette = true
        }
        .toolbarActive(showsCommandPalette)
        .help(String(localized: "Command Palette öffnen", bundle: .main))
        .keyboardShortcut("p", modifiers: [.command, .shift])
    }
}

struct CockpitOverflowToolbarMenu: View {
    @Binding var showsAccounts: Bool
    @Binding var showsUsage: Bool
    @Binding var showsSettings: Bool
    let accountsEnabled: Bool

    var body: some View {
        Menu {
            Button(String(localized: "Accounts & Anmeldung", bundle: .main), systemImage: "person.2") {
                showsAccounts = true
            }
            .disabled(!accountsEnabled)
            Button(String(localized: "Nutzung", bundle: .main), systemImage: "gauge.with.dots.needle.50percent") {
                showsUsage = true
            }
            Divider()
            Button(String(localized: "Einstellungen", bundle: .main), systemImage: "gearshape") {
                showsSettings = true
            }
        } label: {
            Label(String(localized: "Mehr", bundle: .main), systemImage: overflowSymbol)
        }
        .menuStyle(.button)
        .toolbarActive(isPresentingSecondarySurface)
        .help(overflowHelp)
        .accessibilityLabel(String(localized: "Weitere Cockpit-Bereiche", bundle: .main))
        .accessibilityHint(String(
            localized: "Öffnet Accounts, Nutzung und Einstellungen",
            bundle: .main,
        ))
    }

    private var isPresentingSecondarySurface: Bool {
        showsAccounts || showsUsage || showsSettings
    }

    private var overflowSymbol: String {
        isPresentingSecondarySurface ? "ellipsis.circle.fill" : "ellipsis.circle"
    }

    private var overflowHelp: String {
        String(localized: "Weitere Cockpit-Bereiche öffnen", bundle: .main)
    }
}

private extension View {
    /// Toolbar items keep the system's Liquid Glass button shape and hover; an open surface is
    /// shown through the accent color instead of a custom shape inside the glass bubble.
    func toolbarActive(_ isActive: Bool) -> some View {
        foregroundStyle(isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
    }
}
