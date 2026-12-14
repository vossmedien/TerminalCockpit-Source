import AccountFeature
import CockpitInboxFeature
import CodexAPI
import CoreDomain
import DesignSystem
import Diagnostics
import Foundation
import SwiftUI
import VoiceInputFeature

struct CockpitSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var preferredIDEPath: String
    @Binding var defaultsToFullAccess: Bool
    @AppStorage("cockpit.sessions.resume-running-after-restart") var resumesRunningSessions = true
    @AppStorage(CockpitInactiveSessionDeactivator.enabledKey) var deactivatesInactiveSessions = true
    @AppStorage(SessionChecklistSetting.key) var keepsTaskLists = true
    @Binding var uiScaleRaw: String
    @Binding var terminalFontSize: Double
    @Binding var preferredVoiceLocaleIdentifier: String
    @Binding var usesPreciseLocalTranscription: Bool
    @Binding var voiceCustomTerms: String
    @Bindable var voiceInputController: VoiceInputController
    @Bindable var accountController: AccountManagementController
    let accountManagementEnabled: Bool
    let diagnostics: (any DiagnosticExportProviding)?
    let chooseIDE: () -> Void
    let manageAccounts: () -> Void
    var readCapabilities: RuntimeCapabilitiesController.Reader?
    @State var selectedSystemCheckAccountID: AccountID?
    @State private var area = CockpitSettingsArea.general
    @State private var search = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        HStack(spacing: 0) {
            CockpitSettingsAreaList(
                selection: $area, search: $search, areas: visibleAreas, searchFocus: $searchFocused,
            )
            .frame(minWidth: 190, idealWidth: 230, maxWidth: 260)
            Divider()
            VStack(spacing: 0) {
                HStack {
                    Text(area.title)
                        .font(.cockpitSignal(.title))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button(String(localized: "Fertig", bundle: .main)) { dismiss() }
                        // Return in the search field picks an area (onSubmit) instead of closing the window.
                        .keyboardShortcut(searchFocused ? nil : .defaultAction)
                        .buttonStyle(CockpitSignalCapsuleButtonStyle())
                }
                .padding(.horizontal, CockpitSpacing.xLarge)
                .padding(.top, CockpitSpacing.large)
                Form {
                    areaContent(area)
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                .id(area)
            }
        }
        .background(CockpitSignal.ink)
        .cockpitResizableSheet(minWidth: 640, idealWidth: 900, minHeight: 480, idealHeight: 700)
        .task {
            synchronizeSystemCheckSelection()
            await voiceInputController.prepareLocaleSelection(
                explicitIdentifier: preferredVoiceLocaleIdentifier.isEmpty
                    ? nil
                    : preferredVoiceLocaleIdentifier,
            )
        }
        .onChange(of: accountController.accounts.map(\.id)) {
            synchronizeSystemCheckSelection()
        }
        .cockpitSheet(isPresented: systemCheckBinding) {
            AccountDoctorSheet(controller: accountController, readCapabilities: readCapabilities)
        }
        .onDisappear { accountController.dismissSystemCheck() }
        .onExitCommand { dismiss() }
    }
}

extension CockpitSettingsView {
    var terminalArea: some View {
        Section(String(localized: "Terminal", bundle: .main)) {
            VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
                Text("Terminal-Schrift")
                HStack {
                    Stepper(
                        value: $terminalFontSize,
                        in: Double(CockpitTypography.minimumTerminalFontSize)
                            ... Double(CockpitTypography.maximumTerminalFontSize),
                        step: 1,
                    ) {
                        Text("\(Int(terminalFontSize.rounded())) pt")
                            .monospacedDigit()
                            .frame(minWidth: 42, alignment: .trailing)
                    }
                    Button("Standard") {
                        terminalFontSize = Double(CockpitTypography.defaultTerminalFontSize)
                    }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .accessibilityHint(String(
                        localized: "Setzt die Terminal-Schrift auf \(defaultTerminalFontSize) Punkt",
                        bundle: .main,
                    ))
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(String(localized: "Terminal-Schriftgröße", bundle: .main))
            .accessibilityValue(AccessibilityPresentation.settingsTerminalFontValue(terminalFontSize))
            .accessibilityHint(String(
                localized: "Stepper erhöht oder verringert die Schriftgröße der Terminalflächen",
                bundle: .main,
            ))
            Text(String(
                localized: "codex› Terminaltext bleibt unabhängig vom Farbschema kontrastreich.",
                bundle: .main,
            ))
            .font(.system(size: previewFontSize, design: .monospaced))
            .foregroundStyle(CockpitColors.terminalText)
            .padding(CockpitSpacing.small)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CockpitColors.terminal, in: .rect(cornerRadius: CockpitRadius.control))
            .accessibilityLabel("Terminal-Schriftvorschau")
            .accessibilityValue(String(
                localized: "Terminaltext mit \(Int(previewFontSize.rounded())) Punkt",
                bundle: .main,
            ))
            PersistentTerminalsToggle()
        }
    }
}
