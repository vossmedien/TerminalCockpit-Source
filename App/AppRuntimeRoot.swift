import AppShell
import Foundation
import SwiftUI
import TerminalAPI
import TerminalSwiftTermAdapter

struct AppRuntimeRoot: View {
    let loader: AppRuntimeEnvironmentLoader

    var body: some View {
        Group {
            if let environment = loader.environment {
                content(environment)
            } else {
                ProgressView(String(localized: "Terminal Cockpit wird vorbereitet …", bundle: .main))
                    .frame(minWidth: 520, minHeight: 320)
                    .accessibilityLabel(String(localized: "Terminal Cockpit wird vorbereitet", bundle: .main))
            }
        }
        .task {
            AppProviderBudgets.installKeyEntries()
            await loader.load()
            if let environment = loader.environment {
                // Before the first window, and never for an instance refused at the instance lock: it
                // must not spend the real run's mark.
                if environment.startupIssue == nil {
                    CockpitPlannedRestart.releaseAtLaunch(gate: environment.recoveryDecisionGate)
                }
                AppLifecycleDelegate.prepareForTermination = {
                    environment.automation?.stop()
                    // Quitting during the launch hold keeps the previous run's goal record untouched.
                    let held = environment.recoveryDecisionGate.holdsAutomaticWork
                    let visibleCodexGoals = held ? [] : await CockpitTerminationGate.step("visible goals") {
                        await CockpitNativeGoalObservation.capture(sessionCommands: environment.sessionCommands)
                    }
                    CockpitRunningSessionMemory.isTerminating = true
                    CockpitTerminationGate.flushCompanionMirror()
                    CockpitRunningSessionMemory.recordOrchestrationAtTermination(
                        environment.orchestration.map {
                            $0.state.settings.enabled && !CockpitRunningSessionMemory.isOrchestrationPausedByUser
                        } ?? false,
                    )
                    let supervisedGoals = await CockpitTerminationGate.step("supervised goals") {
                        await environment.orchestration?.activeNativeGoalSessionIDs() ?? []
                    }
                    if !held {
                        CockpitRunningSessionMemory.recordActiveGoals(
                            supervisedGoals.union(visibleCodexGoals)
                                .union(CockpitRunningSessionMemory.pendingActiveGoals),
                        )
                    }
                    environment.orchestration?.stopQuotaMonitoring()
                    await CockpitTerminationGate.step("orchestration pause") {
                        await environment.orchestration?.pause()
                    }
                    await CockpitTerminationGate.step("connector shutdown") {
                        await environment.orchestrationConnector?.shutdown()
                    }
                    // Last, and only after the whole preparation of a real run: the running OpenCode turns
                    // end before the tile services do (K3), then the next launch may restore the run
                    // (ADR 0059). A deadline or a repeated quit cancels this task before the mark.
                    if environment.startupIssue == nil, !Task.isCancelled {
                        await OpenCodeRestartInterrupt.interruptThenRecordEnd(
                            gate: environment.recoveryDecisionGate, registry: environment.windowRegistry,
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func content(_ environment: AppRuntimeEnvironment) -> some View {
        if let startupIssue = environment.startupIssue {
            AppStartupFailureView(issue: startupIssue)
        } else {
            CockpitRootView(
                persistence: environment.persistence,
                diagnostics: environment.diagnostics,
                terminalSessionFactory: TerminalSessionFactory {
                    SwiftTermSession(
                        rendererInitiallyActive: false,
                        host: CockpitPersistentTerminals.isEnabled ? TerminalHostClient.bundled() : nil,
                        engine: .current(),
                    )
                },
                sessionCatalog: environment.sessionCatalog,
                sessionCommands: environment.sessionCommands,
                accountManager: environment.accountManager,
                usageManager: environment.usageManager,
                additionalUsageSources: [AppDecisionServices.usageSource] + AppProviderBudgets.sources,
                modelManager: environment.modelManager,
                orchestration: environment.orchestration,
                automation: environment.automation,
                sessionSummaryGenerator: environment.sessionSummaryGenerator,
                orchestrationConnector: environment.orchestrationConnector,
                windowRegistry: environment.windowRegistry,
                recoveryDecisionGate: environment.recoveryDecisionGate,
                voiceInputService: environment.voiceInputService,
                decisionService: AppDecisionServices.client,
                decisionLog: AppDecisionServices.log,
                decisionKeyStatus: AppDecisionServices.keyStatus,
            )
            .environment(\.workflowDocumentReader, AppWorkflowDocuments.reader)
        }
    }
}
