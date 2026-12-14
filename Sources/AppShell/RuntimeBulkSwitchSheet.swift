import CockpitInboxFeature
import CoreDomain
import DesignSystem
import SwiftUI

/// Partial changes use the existing switch path; an omitted field preserves each target's value.
struct RuntimeBulkSwitchSheet: View {
    @Environment(\.dismiss) private var dismiss
    let sessions: [WorkspaceSession]
    let providers: [RuntimeProviderEntry]
    let deepSeekAccountIDs: Set<AccountID>
    let coordinatorAccountID: AccountID?
    let projectLeadSessionIDs: Set<SessionID>
    let loadModels: (AccountID) async -> [RuntimeModelChoice]
    let requestStop: @MainActor () -> Void
    let operation: BulkRuntimeOperationController
    let switchSessions: @MainActor ([SessionID], BulkRuntimeControlRequest) -> Void
    @State private var selected: Set<SessionID>
    @State private var provider: RuntimeProviderID?
    @State private var accountID: AccountID?
    @State private var model: String?
    @State private var effort: String?
    @State private var sandboxMode: CodexSandboxMode?
    @State private var approvalPolicy: CodexApprovalPolicy?
    @State private var acknowledgesFullAccess = false
    @State private var includesCoordinator = false
    @State private var liveModels: [RuntimeModelChoice] = []
    @State private var loadedCatalogKey: String?
    @State private var isLoadingModels = false
    private var isRunning: Bool {
        operation.isRunning
    }

    init(
        sessions: [WorkspaceSession], providers: [RuntimeProviderEntry], deepSeekAccountIDs: Set<AccountID>,
        initialSelection: Set<SessionID>?, initialProvider: RuntimeProviderID?,
        coordinatorAccountID: AccountID?, projectLeadSessionIDs: Set<SessionID> = [],
        loadModels: @escaping (AccountID) async -> [RuntimeModelChoice], requestStop: @escaping @MainActor () -> Void,
        operation: BulkRuntimeOperationController,
        switchSessions: @escaping @MainActor ([SessionID], BulkRuntimeControlRequest) -> Void,
    ) {
        self.sessions = sessions
        self.providers = providers
        self.deepSeekAccountIDs = deepSeekAccountIDs
        self.coordinatorAccountID = coordinatorAccountID
        self.projectLeadSessionIDs = projectLeadSessionIDs
        self.loadModels = loadModels
        self.requestStop = requestStop
        self.operation = operation
        self.switchSessions = switchSessions
        let ids = Set(sessions.map(\.id))
        _selected = State(initialValue: initialSelection?.intersection(ids) ?? ids)
        _includesCoordinator = State(initialValue: Self.includesCoordinator(
            initialSelection: initialSelection, coordinatorAccountID: coordinatorAccountID,
        ))
        _provider = State(initialValue: initialProvider.flatMap { id in
            providers.contains { $0.id == id && $0.supportsThreadTransfer } ? id : nil
        })
    }

    /// Opened for every session, the sheet takes the coordinator along like "Alle auswählen" does: a
    /// switch of all tiles must not leave it alone on the account the user leaves (TC#152).
    static func includesCoordinator(initialSelection: Set<SessionID>?, coordinatorAccountID: AccountID?) -> Bool {
        initialSelection == nil && coordinatorAccountID != nil
    }

    private var switchProviders: [RuntimeProviderEntry] {
        providers.filter(\.supportsThreadTransfer)
    }

    private var accounts: [RuntimeAccountChoice] {
        switchProviders.filter { provider == nil || $0.id == provider }.flatMap(\.accounts)
    }

    private var catalogAccounts: [AccountID] {
        if let accountID {
            return [accountID]
        }
        let coordinator = includesCoordinator ? coordinatorAccountID.map { [$0] } ?? [] : []
        return Array(Set(sessions.filter { selected.contains($0.id) }.map(\.accountID) + coordinator))
            .sorted { $0.rawValue.uuidString < $1.rawValue.uuidString }
    }

    private var catalogKey: String {
        catalogAccounts.map(\.rawValue.uuidString).joined(separator: ",")
    }

    private var models: [RuntimeModelChoice] {
        loadedCatalogKey == catalogKey ? liveModels : []
    }

    private var efforts: [String] {
        if let model {
            return models.first { $0.id == model }?.efforts ?? []
        }
        return Array(Set(models.flatMap(\.efforts))).sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Sessions zentral steuern", systemImage: "slider.horizontal.3").font(.cockpitSignal(.title2))
                Spacer()
                Button(role: .destructive, action: requestStop) {
                    Text("Alles stoppen").foregroundStyle(CockpitSignal.actionText)
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
            }
            Text("Nur ausgewählte Felder ändern. Beibehalten erhält den jeweiligen Wert jeder Session.")
                .foregroundStyle(CockpitSignal.secondary)
            HStack(alignment: .top, spacing: 24) {
                selectionPanel.frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
                settingsPanel.frame(minWidth: 250, idealWidth: 300, maxWidth: 360)
            }.disabled(isRunning)
            if CockpitGlobalStopPolicy.shared.isStopped {
                Label(
                    "GlobalSTOP aktiv: Codex-Konfiguration ändern ist möglich. Sessions bleiben gestoppt.",
                    systemImage: "stop.circle.fill",
                ).foregroundStyle(CockpitSignal.actionText)
            }
            Text("Ein Accountwechsel muss Historie und Goal-ID erhalten. Aktive Turns können unterbrochen werden.")
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
            if operation.hasActivity {
                BulkRuntimeProgressView(operation: operation)
            }
            footer
        }
        .padding(20)
        .cockpitResizableSheet(minWidth: 640, idealWidth: 820, minHeight: 460, idealHeight: 620)
        .modifier(GlobalStopConfirmationPresentation(source: .bulkSheet))
        .task(id: catalogKey) { await refreshModels() }
        .onChange(of: provider) { _, _ in
            if let accountID, !accounts.contains(where: { $0.id == accountID }) {
                self.accountID = nil
            }
        }
    }
}

private extension RuntimeBulkSwitchSheet {
    var selectionPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Offene / laufende Sessions (\(sessions.count))").font(.headline)
            HStack {
                Button("Alle auswählen") {
                    (selected, includesCoordinator) = (Set(sessions.map(\.id)), coordinatorAccountID != nil)
                }
                Button("Keine") { (selected, includesCoordinator) = ([], false) }
                if sessions.contains(where: { projectLeadSessionIDs.contains($0.id) }) {
                    Button("Nur Leads") {
                        selected = Set(sessions.map(\.id)).intersection(projectLeadSessionIDs)
                        includesCoordinator = false
                    }
                }
                Button("Nur Koordinator") {
                    selected.removeAll()
                    includesCoordinator = true
                }
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            List(sessions) { session in
                Toggle(isOn: Binding(get: { selected.contains(session.id) }, set: { isOn in
                    if isOn {
                        selected.insert(session.id)
                    } else {
                        selected.remove(session.id)
                    }
                })) {
                    let current = session.runtimeTarget(deepSeekAccountIDs: deepSeekAccountIDs)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: "\(session.project) · \(session.session)").lineLimit(2)
                        Text(verbatim: [
                            RuntimeProviderCatalog.title(current.provider),
                            session.account,
                            current.model,
                            current.reasoningEffort,
                        ].compactMap(\.self)
                            .joined(separator: " · ")).font(.caption).foregroundStyle(CockpitSignal.secondary)
                    }
                }
                .listRowBackground(CockpitSignal.surface)
            }
            .scrollContentBackground(.hidden)
            .cockpitSignalSurface(radius: CockpitRadius.panel)
            .frame(minHeight: 160, idealHeight: 240, maxHeight: .infinity)
            Toggle("Koordinator einbeziehen", isOn: $includesCoordinator)
            Text("Geschlossene, nicht laufende Sessions bleiben unberührt.")
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
        }
    }

    private var settingsPanel: some View {
        Form {
            Picker("Anbieter", selection: $provider) {
                Text("Beibehalten").tag(nil as RuntimeProviderID?)
                ForEach(switchProviders) { Text(verbatim: $0.title).tag(Optional($0.id)) }
            }
            Picker("Account", selection: $accountID) {
                Text("Beibehalten").tag(nil as AccountID?)
                ForEach(accounts) { Text(verbatim: $0.name).tag(Optional($0.id)) }
            }
            if providers.contains(where: { !$0.supportsThreadTransfer }) {
                Text(verbatim: "OpenCode startet neu als Session/Delegation, nicht per Thread-Wechsel.")
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
            Picker("Modell", selection: $model) {
                Text("Beibehalten").tag(nil as String?)
                ForEach(models) { Text(verbatim: $0.title).tag(Optional($0.id)) }
                if let model, !models.contains(where: { $0.id == model }) {
                    Text("\(model) · nicht bestätigt").tag(Optional(model))
                }
            }.disabled(isLoadingModels)
            Picker("Denkstufe", selection: $effort) {
                Text("Beibehalten").tag(nil as String?)
                ForEach(efforts, id: \.self) { Text(verbatim: $0).tag(Optional($0)) }
                if let effort, !efforts.contains(effort) {
                    Text("\(effort) · nicht bestätigt").tag(Optional(effort))
                }
            }.disabled(isLoadingModels)
            BulkPermissionControls(
                sandboxMode: $sandboxMode, approvalPolicy: $approvalPolicy,
                acknowledgesFullAccess: $acknowledgesFullAccess,
            )
            if isLoadingModels {
                ProgressView("Modelle laden …")
            }
            Text("Anbieter und Account müssen passen. Unbestätigte Modelle und Denkstufen werden abgewiesen.")
                .font(.caption).foregroundStyle(CockpitSignal.secondary)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private var footer: some View {
        HStack {
            Text(includesCoordinator
                ? String(localized: "\(selected.count) Sessions und Koordinator ausgewählt", bundle: .main)
                : String(localized: "\(selected.count) Sessions ausgewählt", bundle: .main))
                .foregroundStyle(CockpitSignal.secondary)
            Spacer()
            // Any batch, also one an agent started; tiles already switching finish on their path.
            if isRunning || BulkRuntimeCancellation.shared.isRunning {
                Button("Weitere Wechsel abbrechen") { BulkRuntimeCancellation.shared.cancelAll() }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .accessibilityIdentifier("runtime.bulk.cancel")
            }
            Button(isRunning ? "Im Hintergrund weiterführen" : "Schließen") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
            Button("Änderungen anwenden", action: apply).keyboardShortcut(.defaultAction)
                .buttonStyle(CockpitSignalActionButtonStyle())
                .disabled(isRunning
                    || (selected.isEmpty && !includesCoordinator)
                    || (sandboxMode == .fullAccess && !acknowledgesFullAccess)
                    || (provider == nil && accountID == nil && model == nil && effort == nil
                        && sandboxMode == nil && approvalPolicy == nil))
        }
    }

    private func apply() {
        guard !isRunning else { return }
        let ids = sessions.map(\.id).filter(selected.contains)
        let changes = BulkRuntimeControlRequest(
            provider: provider,
            accountID: accountID,
            model: model,
            reasoningEffort: effort,
            includesCoordinator: includesCoordinator,
            sandboxMode: sandboxMode, approvalPolicy: approvalPolicy,
        )
        switchSessions(ids, changes)
    }

    private func refreshModels() async {
        let key = catalogKey, accounts = catalogAccounts
        isLoadingModels = true
        var catalogs: [[RuntimeModelChoice]] = []
        for account in accounts {
            guard !Task.isCancelled, key == catalogKey else {
                if key == catalogKey {
                    isLoadingModels = false
                }
                return
            }
            let loaded = await loadModels(account)
            guard !Task.isCancelled, key == catalogKey else { return }
            catalogs.append(loaded)
        }
        guard !Task.isCancelled, key == catalogKey else { return }
        // Unlike the permissive shared picker, an unavailable catalog cannot prove compatibility.
        liveModels = catalogs.isEmpty || catalogs.contains(where: \.isEmpty) ? [] : RuntimeProviderCatalog
            .shared(catalogs)
        loadedCatalogKey = key
        isLoadingModels = false
    }
}
