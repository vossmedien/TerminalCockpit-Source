import CockpitInboxFeature
import CodexAPI
import CoreDomain
import DesignSystem
import ModelFeature
import OrchestrationFeature
import PersistenceAPI
import SwiftUI

struct OrchestrationPanel: View {
    @Environment(\.dismiss) private var dismiss
    let controller: OrchestrationController
    let accounts: [CodexAccountDescriptor]
    let quotaAccounts: [CodexAccountDescriptor]
    let sessions: [WorkspaceSession]
    let modelCatalog: ModelCatalogController
    let projects: [PersistedProject]
    let isRunning: (SessionID) -> Bool
    let connect: (WorkspaceSession, SessionPermissionConfiguration?) -> Void
    let requiresImportedReview: (WorkspaceSession) -> Bool
    let resume: () async -> Void
    let openSession: (SessionID) -> Void
    let dispatchWorkPackage: (OrchestrationWorkPackageID, Int) async -> String
    let workPackageDispatchStatus: (OrchestrationWorkPackageID) -> WorkPackageDispatchStatus?
    let openTerminal: () -> Void
    let terminal: WorkspaceSessionRuntime?
    let terminalOwner: UUID
    @State private var tab = 1
    @State private var resumeRequestID: UUID?
    @State private var resumeTask: Task<Void, Never>?
    @State private var pendingImportedConnection: WorkspaceSession?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if let notice = controller.notice {
                Label(notice, systemImage: "info.circle").font(.callout).textSelection(.enabled)
            }
            Picker(String(localized: "Bereich", bundle: .main), selection: $tab) {
                Text(String(localized: "Einstellungen", bundle: .main)).tag(1)
                Text(String(localized: "Betreute Sitzungen", bundle: .main)).tag(0)
                if controller.codexCoordinatorThreadID != nil {
                    Text(String(localized: "Orchestrator-Terminal", bundle: .main)).tag(3)
                }
            }
            .pickerStyle(.segmented)
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(status)
                    runtimeDetails
                }.font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(String(localized: "Schließen", bundle: .main)) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(minWidth: 800, idealWidth: 1000, minHeight: 600, idealHeight: 740)
        .onChange(of: controller.state.settings.policy.version) { cancelPendingResume() }
        .onChange(of: controller.codexCoordinatorThreadID == nil) { _, gone in
            if gone, tab == 3 {
                tab = 1
            }
        }
        .cockpitSheet(item: $pendingImportedConnection) { session in
            ImportedSessionOpenSheet(session: session, purpose: .orchestration) { permissions in
                pendingImportedConnection = nil
                connect(session, permissions)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Orchestrierung einrichten", bundle: .main)).font(.title2.bold())
                Text(String(localized: "Wer koordiniert, wie selbstständig und welche Sitzungen.", bundle: .main))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if controller.isEvaluating || controller.isRefreshingSnapshots || resumeRequestID != nil {
                ProgressView().controlSize(.small)
            }
            if controller.isPaused, controller.state.settings.enabled {
                Button(String(localized: "Ziele aktualisieren", bundle: .main)) {
                    Task { await controller.refreshSelectedSnapshots() }
                }
                .help(String(
                    localized: "Liest ausgewählte Codex-Goals ohne Modellbewertung oder Worker-Nachricht neu ein.",
                    bundle: .main,
                ))
                .disabled(controller.isRefreshingSnapshots || controller.state.settings.selectedSessions.isEmpty)
            }
            Button(actionTitle) {
                if resumeRequestID != nil {
                    cancelPendingResume()
                } else if controller.isPaused {
                    startResume()
                } else {
                    CockpitRunningSessionMemory.recordExplicitOrchestrationPause()
                    Task { await controller.pause() }
                }
            }
            .disabled(!controller.state.settings.enabled)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case 1:
            OrchestrationSettingsView(
                controller: controller,
                accounts: accounts,
                quotaAccounts: quotaAccounts,
                modelCatalog: modelCatalog,
                projects: projects,
            )
        case 3:
            if let terminal {
                InteractiveTerminalSurface(runtime: terminal, ownerID: terminalOwner, focusesOnAppear: true)
                    .id("\(ObjectIdentifier(terminal))-\(terminalOwner.uuidString)")
                    .task { _ = terminal.transferAttachment(to: terminalOwner) }
                    .padding(CockpitSpacing.small)
                    .background(CockpitColors.terminal)
            } else {
                ContentUnavailableView {
                    Label(String(localized: "Verlauf der Orchestrierung", bundle: .main), systemImage: "terminal")
                } description: {
                    Text(String(
                        localized: """
                        Nach der ersten Bewertung kannst du hier die echte Codex-Sitzung öffnen und ihr \
                        Anweisungen geben.
                        """,
                        bundle: .main,
                    ))
                } actions: {
                    Button(String(localized: "Verlauf öffnen", bundle: .main), action: openTerminal)
                        .disabled(controller.state.settings.orchestratorThreadID == nil)
                }
            }
        default:
            OrchestrationTasksView(
                controller: controller,
                sessions: sessions,
                isRunning: isRunning,
                connect: { session in
                    if requiresImportedReview(session) {
                        pendingImportedConnection = session
                    } else {
                        connect(session, nil)
                    }
                },
                openSession: openSession,
                dispatchWorkPackage: dispatchWorkPackage,
                workPackageDispatchStatus: workPackageDispatchStatus,
            )
        }
    }

    private var status: String {
        let count = controller.state.settings.selectedSessions.count
        let activity = resumeRequestID != nil ? String(localized: "Verbindungen werden hergestellt", bundle: .main)
            : !controller.state.settings.enabled ? String(localized: "Aus", bundle: .main)
            : controller.isPaused ? String(localized: "Pausiert", bundle: .main) : controller.state.settings.mode.title
        return String(
            localized: "\(activity) · \(count) Sessions · \(controller.evaluationCount) Bewertungen",
            bundle: .main,
        )
    }

    private var runtimeDetails: some View {
        HStack(spacing: 12) {
            if let checked = controller.lastCheckedAt {
                Text("Zuletzt geprüft: \(checked.formatted(date: .omitted, time: .shortened))")
            }
            if let tokens = controller.state.tokensUsed {
                Text("Orchestrator: \(tokens) Tokens")
            } else {
                Text("Tokenverbrauch unbekannt")
            }
            Text("\(controller.pendingCount) ausstehend")
            if controller.lastContextCharacters > 0 {
                Text("Letzter Kontext: \(controller.lastContextCharacters) Zeichen")
            }
        }
    }

    private var actionTitle: String {
        if resumeRequestID != nil {
            return String(localized: "Abbrechen", bundle: .main)
        }
        return controller.isPaused ? String(localized: "Fortsetzen", bundle: .main)
            : String(localized: "Pausieren", bundle: .main)
    }

    private func startResume() {
        guard resumeRequestID == nil else { return }
        let requestID = UUID()
        resumeRequestID = requestID
        resumeTask = Task { @MainActor in
            await resume()
            guard resumeRequestID == requestID else { return }
            resumeRequestID = nil
            resumeTask = nil
        }
    }

    private func cancelPendingResume() {
        guard resumeRequestID != nil else { return }
        resumeRequestID = nil
        resumeTask?.cancel()
        resumeTask = nil
        Task { await controller.pause() }
    }
}
