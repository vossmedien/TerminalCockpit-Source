import CockpitInboxFeature
import CompanionAPI
import DesignSystem
import SwiftUI

struct SessionSummarySheet: View {
    let session: WorkspaceSession
    let summaries: CockpitSessionSummaries
    let targets: [CompanionSummaryTarget]
    let defaultTarget: CompanionSummaryTarget?
    let load: () async -> Void
    let start: (CompanionSummaryTarget) throws -> Void
    let cancel: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var provider = ""
    @State private var accountID = UUID()
    @State private var model = ""
    @State private var notice: String?
    @State private var loading = true

    private var accounts: [CompanionSummaryTarget] {
        var seen = Set<UUID>()
        return targets.filter { $0.provider == provider && seen.insert($0.accountID).inserted }
    }

    private var models: [CompanionSummaryTarget] {
        targets.filter { $0.provider == provider && $0.accountID == accountID }
    }

    private var selected: CompanionSummaryTarget? {
        models.first { $0.model == model }
    }

    private var result: CompanionSessionSummary? {
        summaries.result(for: session)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "text.badge.star").font(.title).foregroundStyle(CockpitSignal.info)
                    .padding(10).background(CockpitSignal.surfaceRaised, in: .rect(cornerRadius: CockpitRadius.tile))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Letzte Arbeiten zusammenfassen").font(.cockpitSignal(.title2))
                    Text("\(session.project) · \(session.session)").foregroundStyle(CockpitSignal.secondary)
                    Text("Aus dem verfügbaren Verlauf · deine Session läuft unverändert weiter.")
                        .font(.caption).foregroundStyle(CockpitSignal.secondary)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    selection
                    if let notice {
                        Text(notice).foregroundStyle(CockpitSignal.actionText).textSelection(.enabled)
                    }
                    if let result {
                        SessionSummaryResultView(result: result)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            HStack(spacing: CockpitSpacing.small) {
                Spacer()
                Button("Schließen", systemImage: "xmark") { dismiss() }
                    .labelStyle(.iconOnly).help("Schließen").keyboardShortcut(.cancelAction)
                    .buttonStyle(CockpitIconButtonStyle())
                if result?.status == .running {
                    Button("Generierung abbrechen") {
                        if let result {
                            cancel(result.requestID)
                        }
                    }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                } else {
                    Button("Zusammenfassung erstellen") {
                        do {
                            if let selected {
                                try start(selected); notice = nil
                            }
                        } catch { notice = error.localizedDescription }
                    }
                    .disabled(selected == nil || loading)
                    .buttonStyle(CockpitSignalActionButtonStyle())
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .cockpitResizableSheet(minWidth: 500, idealWidth: 740, minHeight: 420, idealHeight: 620)
        .task {
            await load()
            loading = false
            selectInitial()
        }
        .onChange(of: provider) { selectAccount() }
        .onChange(of: accountID) { model = models.first?.model ?? "" }
        .onChange(of: targets) {
            if selected == nil {
                selectInitial()
            }
        }
    }

    private var selection: some View {
        VStack(alignment: .leading) {
            if loading {
                ProgressView("Verfügbare Accounts und Modelle laden …")
            }
            Picker("Anbieter", selection: $provider) {
                ForEach(Array(Set(targets.map(\.provider))).sorted(), id: \.self) { provider in
                    Text(RuntimeProviderCatalog.title(.init(rawValue: provider))).tag(provider)
                }
            }
            Picker("Account", selection: $accountID) {
                ForEach(accounts) { target in Text(target.account).tag(target.accountID) }
            }
            Picker("Modell", selection: $model) {
                ForEach(models) { target in Text(target.title).tag(target.model) }
            }
            if !loading, targets.isEmpty {
                Text("Kein nutzbarer Account mit Modell verfügbar. Bitte Accounts prüfen.")
                    .foregroundStyle(CockpitSignal.secondary)
            }
        }
        .padding(14)
        .cockpitSignalSurface(radius: CockpitRadius.panel)
        .disabled(result?.status == .running || loading)
    }

    private func selectInitial() {
        let preferred = defaultTarget.flatMap { preferred in targets.first { $0.id == preferred.id } }
        guard let first = preferred ?? targets.first else {
            return
        }
        provider = first.provider
        accountID = first.accountID
        model = first.model
    }

    private func selectAccount() {
        if !accounts.contains(where: { $0.accountID == accountID }) {
            accountID = accounts.first?.accountID ?? UUID()
        }
        if selected == nil {
            model = models.first?.model ?? ""
        }
    }
}
