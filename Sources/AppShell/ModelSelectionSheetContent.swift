import CodexAPI
import CoreDomain
import DesignSystem
import Foundation
import ModelFeature
import SessionFeature
import SwiftUI

extension ModelSelectionSheet {
    var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(request.isExistingSession ? String(localized: "Modell wechseln", bundle: .main)
                : request.isNewChat ? String(localized: "Neuer Chat", bundle: .main)
                : String(localized: "Neue Session konfigurieren", bundle: .main))
                .font(.cockpitSignal(.title2))
                .foregroundStyle(CockpitSignal.paper)
            Text(providerSubtitle)
                .font(.callout)
                .foregroundStyle(CockpitSignal.secondary)
        }
    }

    private var providerSubtitle: String {
        switch provider {
        case .claude:
            String(localized: "Claude Code läuft mit deiner lokalen Anmeldung direkt im Terminal.", bundle: .main)
        case .googleAI:
            String(
                localized: "Die verfügbaren Gemini-Modelle und Reasoning-Stufen stammen aus der Antigravity-CLI.",
                bundle: .main,
            )
        case .deepSeek:
            String(
                localized: "Die verfügbaren Modelle und Reasoning-Stufen stammen live vom DeepSeek-Server.",
                bundle: .main,
            )
        case .openAI, .xAI:
            String(
                localized: "Die verfügbaren Modelle und Reasoning-Stufen stammen live vom Codex App-Server.",
                bundle: .main,
            )
        }
    }

    @ViewBuilder
    var content: some View {
        if controller.loadingAccounts.contains(selectedAccountID) {
            ProgressView(String(localized: "Modellkatalog wird geladen …", bundle: .main))
                .frame(maxWidth: .infinity, minHeight: 180)
        } else {
            switch controller.state(for: selectedAccountID) {
            case let .available(catalog):
                catalogContent(catalog)
            case let .unavailable(message):
                CockpitSignalEmptyState(
                    String(localized: "Modelle nicht verfügbar", bundle: .main),
                    systemImage: "exclamationmark.triangle",
                    message: message,
                )
            case nil:
                ProgressView(String(localized: "Modellkatalog wird vorbereitet …", bundle: .main))
                    .frame(maxWidth: .infinity, minHeight: 180)
            }
        }
    }

    func catalogContent(_ catalog: ModelCatalogSnapshot) -> some View {
        let models = catalog.visibleModels
        let selected = models.first { $0.id == selectedModelID }
        return VStack(alignment: .leading, spacing: 14) {
            Picker(String(localized: "Modell", bundle: .main), selection: $selectedModelID) {
                ForEach(models) { model in
                    Text(model.displayName).tag(model.id)
                }
            }
            .onChange(of: selectedModelID) { resetReasoning(for: models) }

            Picker("Reasoning", selection: $selectedReasoning) {
                ForEach(selected?.reasoningOptions ?? [], id: \.effort) { option in
                    Text(option.effort.capitalized).tag(option.effort)
                }
            }

            if let selected {
                Text(selected.description).font(.callout).foregroundStyle(CockpitSignal.secondary)
                if let message = selected.availabilityMessage {
                    Label(message, systemImage: "info.circle").font(.callout)
                }
                if let upgrade = selected.upgrade {
                    Label(
                        upgrade.copy ?? String(
                            localized: "Upgrade auf \(upgrade.model) verfügbar.",
                            bundle: .main,
                        ),
                        systemImage: "arrow.up.circle",
                    )
                    .font(.callout)
                    .foregroundStyle(CockpitSignal.info)
                }
            }

            fallbackNotice(catalog)
            if !request.isExistingSession {
                Divider()
                agentModeControls
            }
            newSessionPermissionControls
            newSessionMemoryControls
            existingSessionControls
        }
    }

    @ViewBuilder
    var newSessionMemoryControls: some View {
        if !request.isExistingSession {
            Divider()
            Text("Memory").font(.headline)
            MemoryPackPicker(
                selection: $memory,
                projectPath: projectRootPath,
                accountID: selectedAccountID,
                requiresCrossAccountAcknowledgement: true,
                acknowledgesCrossAccountUse: $acknowledgesCrossAccountUse,
            )
        }
    }

    @ViewBuilder
    var newSessionPermissionControls: some View {
        if !request.isExistingSession {
            Divider()
            Text(String(localized: "Berechtigungen", bundle: .main)).font(.headline)
            PermissionConfigurationPicker(
                permissions: $permissions,
                acknowledgesFullAccess: $acknowledgesFullAccess,
            )
        }
    }

    @ViewBuilder
    func fallbackNotice(_ catalog: ModelCatalogSnapshot) -> some View {
        let resolution = ModelSelectionResolver.resolve(
            requestedModel: request.session.model,
            requestedReasoning: request.session.reasoning,
            in: catalog,
        )
        switch resolution.notice {
        case .exact:
            EmptyView()
        case let .reasoningFallback(previous):
            let message = String(
                localized: "Die bisherige Reasoning-Stufe „\(previous)“ ist nicht mehr verfügbar. ",
                bundle: .main,
            )
                + String(localized: "Die Server-Vorgabe ist vorausgewählt.", bundle: .main)
            Label(message, systemImage: "info.circle")
                .foregroundStyle(CockpitSignal.info)
        case .modelFallback where !request.isExistingSession:
            // A new session has no previous model; the preselected default needs no warning.
            EmptyView()
        case let .modelFallback(previous):
            let previousName = previous ?? String(localized: "unbekannt", bundle: .main)
            let message = String(
                localized: "Das bisherige Modell „\(previousName)“ fehlt im aktuellen Katalog. ",
                bundle: .main,
            )
                + String(
                    localized:
                    "Das Server-Standardmodell ist nur vorausgewählt; gewechselt wird erst nach deiner Bestätigung.",
                    bundle: .main,
                )
            Label(message, systemImage: "info.circle")
                .foregroundStyle(CockpitSignal.info)
        }
    }

    @ViewBuilder
    var existingSessionControls: some View {
        if request.isExistingSession {
            let message = String(
                localized: "Bei langen Sessions kann ein Modellwechsel Antwortstil und Kontextverhalten verändern. ",
                bundle: .main,
            )
                + String(localized: "Thread und Projekt bleiben erhalten.", bundle: .main)
            Label(message, systemImage: "text.bubble").font(.callout)
            if request.sourceIsActive {
                Picker(String(localized: "Aktiver Turn", bundle: .main), selection: $turnPolicy) {
                    Text(String(localized: "Fertigwerden lassen", bundle: .main))
                        .tag(SessionHandoffTurnPolicy.waitForCompletion)
                    Text(String(localized: "Jetzt unterbrechen", bundle: .main))
                        .tag(SessionHandoffTurnPolicy.interruptActiveTurn)
                }
                .pickerStyle(.segmented)
            }
        }
    }
}
