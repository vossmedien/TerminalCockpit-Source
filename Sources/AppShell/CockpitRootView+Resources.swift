import DesignSystem
import Foundation
import PerformanceSupport
import SwiftUI
import TerminalAPI

extension CockpitRootView {
    var resourceButton: some View {
        Button {
            if resourceController == nil {
                resourceController = CockpitResourceController(
                    reader: .init(observe: { try await resourceObservation() }),
                    labels: { resourceLabels },
                )
            }
            resourceController?.controlRows = { resourceControlRows }
            showsResources = true
        } label: {
            CockpitResourceToolbarLabel()
        }
        .disabled(!didBootstrapWorkspace)
        .accessibilityIdentifier("cockpit.resources")
    }

    @ViewBuilder var resourceSheet: some View {
        if let resourceController {
            CockpitResourceView(controller: resourceController)
                .toolbar {
                    Button("Schließen") { showsResources = false }.keyboardShortcut(.cancelAction)
                }
                .onChange(of: resourceSessionBindings) { resourceController.invalidate() }
                .onChange(of: resourceCoordinatorBinding) { resourceController.invalidate() }
        }
    }

    private func resourceObservation() async throws -> ProcessResourceObservation {
        let before = resourceSessionBindings
        let coordinator = resourceCoordinatorBinding
        let appPID = ProcessInfo.processInfo.processIdentifier
        guard let appStart = ProcessStartIdentity.capture(appPID) else {
            throw ProcessResourceMeasurementError.invalidObservation
        }
        let runtimes = await orchestration?.existingProcessBindings() ?? .init(sourceAvailable: false)
        let host = await Task.detached { CockpitResourceHostObservation.read() }.value
        guard !Task.isCancelled, before == resourceSessionBindings, coordinator == resourceCoordinatorBinding else {
            throw ProcessResourceMeasurementError.bindingsChanged
        }
        return CockpitResourceObservation.project(
            app: .init(processIdentifier: appPID, seconds: appStart.seconds, microseconds: appStart.microseconds),
            sessions: before, host: host, runtimes: runtimes, coordinator: coordinator,
        )
    }

    var resourceSessionBindings: [CockpitResourceSessionBinding] {
        let bindings: [CockpitResourceSessionBinding] = workspaceSessions.map { session in
            let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
            let expectedKey = session.isClaudeSession ? "session-\(session.id.rawValue.uuidString)"
                : "codex-cli-\(session.accountID.rawValue)-\(session.id.rawValue)"
            return .init(
                sessionID: session.id, projectID: session.projectID, accountID: session.accountID,
                threadID: session.threadID, hostKey: lifecycle?.persistenceKey ?? expectedKey,
                processIdentifier: lifecycle?.processIdentifier, identity: lifecycle?.existingProcessIdentity,
            )
        }
        // Keyed once: `owner` builds five strings, per comparison in the sort.
        return bindings.map { ($0.owner.id, $0) }.sorted { $0.0 < $1.0 }.map(\.1)
    }

    private var resourceCoordinatorBinding: CockpitResourceInfrastructureBinding? {
        guard let lifecycle = orchestrationTerminal?.lifecycle,
              let pid = lifecycle.processIdentifier else { return nil }
        return .init(
            id: "orchestrator-terminal", revision: orchestrationTerminal?.threadID ?? "coordinator",
            processIdentifier: pid, identity: lifecycle.existingProcessIdentity,
        )
    }

    private var resourceLabels: CockpitResourceLabels {
        var owners = Dictionary(uniqueKeysWithValues: workspaceSessions.map {
            ($0.id.rawValue.uuidString, $0.session + " · " + $0.account)
        })
        let app = String(localized: "Cockpit-App", bundle: .main)
        let host = String(localized: "Persistenter Terminalhost", bundle: .main)
        let coordinator = String(localized: "Orchestrator", bundle: .main)
        owners["cockpit-app"] = app
        owners["terminal-host"] = host
        owners["orchestrator-terminal"] = coordinator
        for account in accountController.accounts {
            owners["coordinator:" + account.id.rawValue.uuidString] = coordinator + " · " + account.alias
        }
        var sources = Dictionary(uniqueKeysWithValues: workspaceSessions.map {
            ("terminal:" + $0.id.rawValue.uuidString, $0.session + " · " + $0.account)
        })
        sources["cockpit-app"] = app
        sources["terminal-host"] = host
        sources["orchestrator-terminal"] = coordinator
        sources["orchestration-runtime"] = String(localized: "Native Orchestrator-Backends", bundle: .main)
        for account in accountController.accounts {
            sources["runtime:" + account.id.rawValue.uuidString + "/coordinator"] = coordinator + " · " + account.alias
        }
        for session in workspaceSessions {
            sources["runtime:" + session.accountID.rawValue.uuidString + "/" + session.id.rawValue.uuidString]
                = session.session + " · " + session.account
        }
        return .init(
            owners: owners,
            projects: Dictionary(uniqueKeysWithValues: projectController.projects.map { (
                $0.id.rawValue.uuidString,
                $0.name,
            ) }),
            sources: sources,
        )
    }
}

/// The toolbar's resource label; only this view observes the agent count, never the root body (ADR 0043).
struct CockpitResourceToolbarLabel: View {
    var body: some View {
        let ceiling = CockpitAgentProcessCeiling.shared
        if ceiling.isExceeded, let running = ceiling.running {
            // Only above the soft ceiling: the count next to the icon, as the concept (22.11.2026) shows.
            Label {
                Text(String(localized: "Ressourcen", bundle: .main))
            } icon: {
                HStack(spacing: 4) {
                    Image(systemName: "cpu")
                    Text(verbatim: "\(running)/\(ceiling.limit)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(CockpitSignal.working, in: Capsule())
                        .foregroundStyle(.black)
                }
            }
            .help(String(
                localized: "\(running) Agenten laufen, Grenze \(ceiling.limit): untätige Sessions ruhen 2 Minuten.",
                bundle: .main,
            ))
        } else {
            Label(String(localized: "Ressourcen", bundle: .main), systemImage: "cpu")
        }
    }
}
