import DesignSystem
import SwiftUI

/// The areas of the settings window (board docs/design/2026-11-20-signal-alle-bereiche, artboard
/// `Einstellungen`): a searchable list on the left, the chosen area's groups on the right.
enum CockpitSettingsArea: String, CaseIterable, Identifiable {
    case general, toolbar, appearance, terminal, voice, accounts, board, jev, companion, diagnostics

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .general: String(localized: "Allgemein", bundle: .main)
        case .toolbar: String(localized: "Werkzeugleiste", bundle: .main)
        case .appearance: String(localized: "Darstellung", bundle: .main)
        case .terminal: String(localized: "Terminal", bundle: .main)
        case .voice: String(localized: "Sprache und Diktat", bundle: .main)
        case .accounts: String(localized: "Konten und Anmeldung", bundle: .main)
        case .board: String(localized: "Board und Leitstand", bundle: .main)
        case .jev: String(localized: "Jev-Freigaben", bundle: .main)
        case .companion: String(localized: "iPhone und Mitteilungen", bundle: .main)
        case .diagnostics: String(localized: "Diagnose", bundle: .main)
        }
    }

    var systemImage: String {
        switch self {
        case .general: "gearshape"
        case .toolbar: "menubar.rectangle"
        case .appearance: "paintpalette"
        case .terminal: "terminal"
        case .voice: "waveform"
        case .accounts: "person.2"
        case .board: "rectangle.split.3x1"
        case .jev: "brain.head.profile"
        case .companion: "iphone"
        case .diagnostics: "stethoscope"
        }
    }

    /// Words the search also finds the area by: the groups and the main settings it holds.
    private var keywords: [String] {
        switch self {
        case .general: ["IDE", "yolo", "Projekte", "Fenster", "Anweisung", "Schlafen", "Externe Agenten", "Gruppen"]
        case .toolbar: ["Toolbar", "Symbolleiste"]
        case .appearance: ["Textgröße", "Menüleiste", "Kacheln", "Zeilen"]
        case .terminal: ["Schrift", "Terminals"]
        case .voice: ["Spracheingabe", "Mikrofon", "Whisper", "Soniox"]
        case .accounts: ["Accounts", "Systemcheck", "Profil"]
        case .board: ["WIP", "Kanban", "Leitstand", "Browser"]
        case .jev: ["Jev", "OpenRouter", "Notaus"]
        case .companion: ["iPhone", "Companion", "Koppeln", "Mitteilungen"]
        case .diagnostics: ["Datenschutz", "Export", "Problem"]
        }
    }

    func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return true }
        return ([title] + keywords).contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

extension CockpitSettingsView {
    /// Jev's area only exists while Jev is available (`visibleAreas`); the guard keeps a stale selection empty.
    @ViewBuilder private var jevArea: some View {
        if CockpitJev.shared.isAvailable {
            JevSettingsSection()
        }
    }

    @ViewBuilder
    func areaContent(_ area: CockpitSettingsArea) -> some View {
        switch area {
        case .general: generalArea
        case .toolbar: toolbarArea
        case .appearance: appearanceArea
        case .terminal: terminalArea
        case .voice:
            VoiceInputSettingsSection(
                preferredLocaleIdentifier: $preferredVoiceLocaleIdentifier,
                usesPreciseLocalTranscription: $usesPreciseLocalTranscription,
                customTerms: $voiceCustomTerms,
                controller: voiceInputController,
            )
        case .accounts: accountSettingsSection
        case .board:
            BoardWIPLimitSettingsSection()
            LeitstandSettingsSection()
        case .jev: jevArea
        case .companion:
            CompanionSettingsSection()
            NotificationTargetsSettingsSection()
        case .diagnostics: DiagnosticExportSection(exporter: diagnostics)
        }
    }

    var visibleAreas: [CockpitSettingsArea] {
        CockpitSettingsArea.allCases.filter { $0 != .jev || CockpitJev.shared.isAvailable }
    }

    @ViewBuilder private var generalArea: some View {
        Section(String(localized: "Projekte", bundle: .main)) {
            LabeledContent("Bevorzugte IDE") {
                Text(ideTitle).lineLimit(1).frame(minWidth: 120, maxWidth: .infinity, alignment: .trailing)
            }
            Button(String(localized: "IDE auswählen …", bundle: .main), action: chooseIDE)
            Toggle(
                String(localized: "Aufgabenlisten der Sessions (ab dem nächsten Start einer Kachel)", bundle: .main),
                isOn: $keepsTaskLists,
            )
            Toggle(
                String(localized: "Laufende Sessions nach Neustart fortsetzen", bundle: .main),
                isOn: $resumesRunningSessions,
            )
            Toggle(
                String(localized: "Untätige Sessions sicher schlafen legen", bundle: .main),
                isOn: $deactivatesInactiveSessions,
            )
            CockpitSleepQuietPeriodPicker().disabled(!deactivatesInactiveSessions)
        }
        StandingInstructionSettings()
        ProjectGroupingSettings()
        Section(String(localized: "Fenster", bundle: .main)) {
            supportingText(
                String(localized: "Jedes Fenster speichert Größe und Sidebar separat. ", bundle: .main)
                    + String(localized: "Nur das Hauptfenster steuert Sessions. ", bundle: .main)
                    + String(
                        localized: """
                        Wird das Hauptfenster geschlossen, übernimmt genau ein verbleibendes Fenster \
                        automatisch.
                        """,
                        bundle: .main,
                    ),
            )
        }
        cautionSection
    }

    /// Switches that widen what runs without asking, apart from the harmless ones (board: "Mit Vorsicht").
    private var cautionSection: some View {
        Section {
            Toggle("Neue Sessions standardmäßig mit --yolo starten", isOn: $defaultsToFullAccess)
            supportingText(String(
                localized: "Vollzugriff ohne Rückfragen. Bestehende Sessions behalten ihre Rechte.",
                bundle: .main,
            ))
            ExternalAgentControlToggle()
        } header: {
            Text(String(localized: "Mit Vorsicht", bundle: .main))
                .foregroundStyle(CockpitSignal.actionText)
        }
    }

    private var toolbarArea: some View {
        Section("Toolbar") {
            LabeledContent("Personalisierung") {
                Text(String(localized: "Darstellung › Toolbar anpassen …", bundle: .main))
            }
            supportingText(String(
                localized: "Elemente können nativ ein-, ausgeblendet und neu angeordnet werden.",
                bundle: .main,
            ))
        }
    }

    private var appearanceArea: some View {
        Section(String(localized: "Darstellung", bundle: .main)) {
            CockpitUsageMenuBarSetting()
            Picker(String(localized: "UI-Textgröße", bundle: .main), selection: uiScaleBinding) {
                ForEach(CockpitUIScale.allCases) { scale in
                    Text(scale.title).tag(scale)
                }
            }
            .accessibilityHint(String(
                localized: "Vergrößert alle Cockpit-Texte unabhängig von der Terminal-Schrift",
                bundle: .main,
            ))
            GridMinimumLinesSetting()
            supportingText(
                String(
                    localized: "Sessionkacheln werden direkt am Griff unten rechts vergrößert oder verkleinert. ",
                    bundle: .main,
                )
                    + String(localized: "Sie rasten ein; Nachbarkacheln füllen die Zeile automatisch.", bundle: .main),
            )
        }
    }
}
