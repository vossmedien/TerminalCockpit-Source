import CoreDomain
import DesignSystem
import ModelFeature
import OrchestrationFeature
import SwiftUI

enum NewSessionManualChoice {
    case codex(AccountID, ModelSelection, SessionPermissionConfiguration, MemoryPackConfiguration, String)
    case claude(ClaudeSessionChoice)
    case antigravity(AntigravityModeSessionChoice)
}

struct NewSessionTaskSubmissionFailure: LocalizedError {
    let message: String
    let canAmend: Bool
    var errorDescription: String? {
        message
    }
}

extension ModelSelectionSheet {
    var isTaskFirst: Bool {
        !request.isExistingSession && !request.isNewChat && submitTask != nil
    }

    var taskFirstContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Neue Session").font(.cockpitSignal(.title2)).foregroundStyle(CockpitSignal.paper)
            Label(request.session.project, systemImage: "folder").foregroundStyle(CockpitSignal.secondary)
            Text("Was soll erledigt werden?").font(.headline).foregroundStyle(CockpitSignal.paper)
            TextEditor(text: $taskDraft).frame(height: 150)
                .cockpitSignalTextField()
                .accessibilityLabel("Aufgabe für die neue Session").disabled(taskBusy || taskUncertain)
            HStack {
                taskDictationControl
                Spacer()
                Text(taskDraft.count, format: .number)
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
            taskFirstProviderPicker
            taskFirstAccountPicker
            taskFirstVoiceFeedback
            Text(automaticProvider
                ? """
                Der Orchestrator wählt Anbieter, Account, Modell und Denkstufe passend zur Aufgabe \
                und zum verfügbaren Kontingent.
                """
                : automaticSelection ? "Der Orchestrator wählt Modell und Denkstufe innerhalb dieses Anbieters."
                : "Die Aufgabe startet mit deinen erweiterten Einstellungen.")
                .font(.callout).foregroundStyle(CockpitSignal.secondary).fixedSize(horizontal: false, vertical: true)
            taskFirstAdvancedSection
            if let taskError {
                Label(taskError, systemImage: "exclamationmark.triangle").foregroundStyle(CockpitSignal.actionText)
            }
            if taskBusy {
                ProgressView("Sessionstart wird abgestimmt …").controlSize(.small)
            }
            taskFirstActionButtons
        }
    }

    @ViewBuilder
    private var taskFirstVoiceFeedback: some View {
        if voice?.target == .newSessionDraft(request.id) {
            if let partial = voice?.partialTranscript, !partial.isEmpty {
                Text(partial).font(.callout).foregroundStyle(CockpitSignal.secondary)
            }
            if let failure = voice?.failureMessage {
                Text(failure).font(.callout).foregroundStyle(CockpitSignal.actionText)
            }
        }
    }

    private var taskFirstAdvancedSection: some View {
        DisclosureGroup("Erweiterte Einstellungen", isExpanded: $advancedExpanded) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    agentModeControls
                    planStartPicker
                    if automaticProvider {
                        Text("Wähle einen Anbieter, um Modell, Account und Ordner selbst festzulegen.")
                            .font(.callout).foregroundStyle(CockpitSignal.secondary)
                        Text(request.projectRootPath).font(.caption).textSelection(.enabled)
                    } else {
                        Toggle("Modell automatisch wählen", isOn: $automaticSelection)
                    }
                    if !automaticProvider, !automaticSelection {
                        if provider == .claude {
                            workingDirectoryControls
                            claudeContent
                        } else if provider == .googleAI {
                            workingDirectoryControls
                            antigravityContent
                        } else {
                            accountPicker
                            workingDirectoryControls
                            content
                        }
                    } else if !automaticProvider {
                        Text(request.projectRootPath).font(.caption).textSelection(.enabled)
                    }
                }.padding(.top, 8)
            }.frame(maxHeight: 330)
        }.disabled(taskBusy || taskUncertain)
    }

    private var taskFirstActionButtons: some View {
        HStack(spacing: CockpitSpacing.small) {
            Spacer()
            Button("Abbrechen") { dismiss() }.keyboardShortcut(.cancelAction).disabled(taskBusy)
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
            Button(taskUncertain ? "Startstatus prüfen" : "Aufgabe abschicken") { Task { await sendTask() } }
                .keyboardShortcut(.defaultAction).buttonStyle(CockpitSignalActionButtonStyle())
                .disabled(taskSubmissionDisabled)
        }
    }

    /// `nil` is "Automatisch"; choosing a provider deliberately limits the choice to it.
    var taskFirstProviderChoice: Binding<SessionProvider?> {
        Binding {
            automaticProvider ? nil : provider
        } set: { choice in
            automaticProvider = choice == nil
            if let choice {
                provider = choice
            }
        }
    }

    var taskFirstProviderPicker: some View {
        Picker("Anbieter", selection: taskFirstProviderChoice) {
            Text("Automatisch").tag(SessionProvider?.none)
            ForEach(taskFirstProviders) { Text($0.title).tag(SessionProvider?.some($0)) }
        }
        .pickerStyle(.segmented)
        .accessibilityHint(Text("Automatisch lässt den Orchestrator Anbieter und Account wählen."))
        .disabled(taskBusy || taskUncertain)
        .onChange(of: provider) {
            syncDefaultAccountForSelectedProvider()
        }
    }

    @ViewBuilder
    var taskFirstAccountPicker: some View {
        if automaticProvider {
            Picker(String(localized: "Account", bundle: .main), selection: .constant(0)) {
                Text("Automatisch").tag(0)
            }
            .pickerStyle(.menu)
            .disabled(true)
        } else if provider == .claude {
            let accounts = ClaudeAccountsController.shared.accounts
            if !accounts.isEmpty {
                Picker(String(localized: "Account", bundle: .main), selection: $claudeAccountID) {
                    ForEach(accounts) { Text($0.alias).tag($0.id) }
                }
                .pickerStyle(.menu)
                .disabled(taskBusy || taskUncertain)
            }
        } else if provider == .googleAI {
            let accounts = AntigravityAccountsController.shared.accounts
            if !accounts.isEmpty {
                Picker(String(localized: "Account", bundle: .main), selection: $antigravityAccountID) {
                    ForEach(accounts) { Text($0.alias).tag($0.id) }
                }
                .pickerStyle(.menu)
                .disabled(taskBusy || taskUncertain)
            }
        } else if !providerAccounts.isEmpty {
            Picker(String(localized: "Account", bundle: .main), selection: $selectedAccountID) {
                ForEach(providerAccounts, id: \.id) { Text($0.name).tag($0.id) }
            }
            .pickerStyle(.menu)
            .disabled(taskBusy || taskUncertain)
        }
    }
}
