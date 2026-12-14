import AccountFeature
import AccountRuntimeAdapter
import AppKit
import AppShell
import CodexAPI
import CodexAppServerAdapter
import CodexLaunchAdapter
import CodexRuntime
import CoreDomain
import Diagnostics
import Foundation
import GitWorkspaceAdapter
import MacIntegration
import MemoryFeature
import ModelFeature
import OrchestrationFeature
import OrchestrationRuntimeAdapter
import PersistenceAPI
import SessionFeature
import SQLitePersistenceAdapter
import UsageFeature
import VoiceInputFeature
import VoiceInputSpeechAdapter

struct AppRuntimeEnvironment {
    let persistence: (any AppPersistence)?
    let startupIssue: CockpitStartupIssue?
    let diagnostics: DiagnosticStore?
    let sessionCatalog: SessionCatalog?
    let sessionCommands: SessionCommandCoordinator?
    let accountManager: (any AccountRuntimeManaging)?
    let usageManager: (any UsageRuntimeManaging)?
    let modelManager: (any ModelRuntimeManaging)?
    let orchestration: OrchestrationController?
    let automation: CockpitAutomationCoordinator?
    let sessionSummaryGenerator: (any SessionSummaryGenerating)?
    let orchestrationConnector: (any OrchestrationSessionConnecting)?
    let windowRegistry: CockpitWindowRegistry
    let recoveryDecisionGate: CockpitRecoveryDecisionGate
    let voiceInputService: (any VoiceInputService)?
    let instanceLock: ApplicationInstanceLock?
    let launchMarker: LaunchMarkerStore?
    let launchTerminationObserver: LaunchTerminationObserver?

    @MainActor
    static func live() async -> Self {
        // The fence key file is read once off the main thread, usually before the first relay needs it.
        Task.detached(priority: .utility) { CockpitRelayFence.preloadKey() }
        return switch await prepare() {
        case let .blocked(issue):
            blockedEnvironment(issue: issue)
        case let .ready(
            instanceLock,
            persistence,
            startupIssue,
            diagnostics,
            sessionServices,
            launchMarker,
            previousLaunchCrashed,
        ):
            readyEnvironment(
                instanceLock: instanceLock, persistence: persistence, startupIssue: startupIssue,
                diagnostics: diagnostics, sessionServices: sessionServices, launchMarker: launchMarker,
                previousLaunchCrashed: previousLaunchCrashed,
            )
        }
    }

    @MainActor
    private static func readyEnvironment(
        instanceLock: ApplicationInstanceLock,
        persistence: (any AppPersistence)?,
        startupIssue: CockpitStartupIssue?,
        diagnostics: DiagnosticStore?,
        sessionServices: SessionServices?,
        launchMarker: LaunchMarkerStore,
        previousLaunchCrashed: Bool,
    ) -> Self {
        let manager = sessionServices?.manager
        CockpitGitWorkspace.configure(executor: GitProcessExecutor(), observesChanges: true)
        CockpitPersistentTerminals.configureRetainedFrontendStop { key in
            try await stopRetainedFrontend(key: key)
        }
        let catalogs = makeModelCatalog(manager)
        return Self(
            persistence: persistence,
            startupIssue: startupIssue,
            diagnostics: diagnostics,
            sessionCatalog: sessionServices?.catalog,
            sessionCommands: sessionServices?.commands,
            accountManager: manager,
            usageManager: manager,
            modelManager: catalogs,
            orchestration: sessionServices.flatMap { services in
                persistence.flatMap { $0 as? any OrchestrationPersistence }.map {
                    OrchestrationController(
                        runtime: OrchestrationRuntimeRouter(codex: services.orchestration, catalogs: catalogs),
                        persistence: $0,
                        quotaReader: services.manager,
                    )
                }
            },
            automation: makeAutomation(persistence),
            sessionSummaryGenerator: sessionServices?.summaries,
            orchestrationConnector: sessionServices?.orchestration,
            windowRegistry: CockpitWindowRegistry(),
            recoveryDecisionGate: makeLaunchGate(previousLaunchCrashed: previousLaunchCrashed),
            voiceInputService: makeVoiceInputService(at: applicationSupportRoot()),
            instanceLock: instanceLock,
            launchMarker: launchMarker,
            launchTerminationObserver: LaunchTerminationObserver(
                launchMarker: launchMarker,
                notificationName: NSApplication.willTerminateNotification,
            ),
        )
    }

    private static func prepare() async -> AppRuntimePreparation {
        await Task.detached(priority: .userInitiated) {
            let root = applicationSupportRoot()
            let instanceLock: ApplicationInstanceLock
            do {
                instanceLock = try makeInstanceLock(at: root)
            } catch {
                return .blocked(startupIssue(for: error))
            }
            let persistenceResult = makePersistence(at: root.appending(path: "cockpit.sqlite"))
            let persistence = persistenceResult.persistence
            let diagnostics = try? DiagnosticStore(directory: root.appending(path: "Diagnostics"))
            let sessionServices: SessionServices? = if let persistence {
                await makeSessionServices(root: root, persistence: persistence)
            } else {
                nil
            }
            let launchMarker = LaunchMarkerStore(fileURL: root.appending(path: "active-launch.marker"))
            let previousLaunchCrashed = (try? launchMarker.beginLaunch()) ?? false
            return .ready(
                instanceLock: instanceLock,
                persistence: persistence,
                startupIssue: persistenceResult.issue,
                diagnostics: diagnostics,
                sessionServices: sessionServices,
                launchMarker: launchMarker,
                previousLaunchCrashed: previousLaunchCrashed,
            )
        }.value
    }

    @MainActor
    private static func blockedEnvironment(issue: CockpitStartupIssue) -> Self {
        Self(
            persistence: nil,
            startupIssue: issue,
            diagnostics: nil,
            sessionCatalog: nil,
            sessionCommands: nil,
            accountManager: nil,
            usageManager: nil,
            modelManager: nil,
            orchestration: nil,
            automation: nil,
            sessionSummaryGenerator: nil,
            orchestrationConnector: nil,
            windowRegistry: CockpitWindowRegistry(),
            recoveryDecisionGate: CockpitRecoveryDecisionGate(previousLaunchCrashed: false),
            voiceInputService: nil,
            instanceLock: nil,
            launchMarker: nil,
            launchTerminationObserver: nil,
        )
    }

    private static func makeInstanceLock(at root: URL) throws -> ApplicationInstanceLock {
        try ApplicationInstanceLock(fileURL: root.appending(path: "active-instance.lock"))
    }

    private static func startupIssue(for error: Error) -> CockpitStartupIssue {
        if error as? ApplicationInstanceLockError == .alreadyRunning {
            CockpitStartupIssue(
                title: String(localized: "Terminal Cockpit läuft bereits", bundle: .main),
                message: String(localized: "Eine andere Instanz verwendet diesen Datenordner. ", bundle: .main)
                    + String(localized: "Diese Instanz öffnet weder Datenbank noch Sessions.", bundle: .main),
                nextAction: String(
                    localized: "Wechsle zur geöffneten Instanz oder beende sie vollständig und starte erneut.",
                    bundle: .main,
                ),
            )
        } else {
            CockpitStartupIssue(
                title: String(localized: "Startschutz konnte nicht aktiviert werden", bundle: .main),
                message: String(
                    localized: "Datenbank und Sessions bleiben geschlossen, um parallele Zugriffe zu verhindern.",
                    bundle: .main,
                ),
                nextAction: String(
                    localized: "Prüfe die Rechte des App-Supportordners und starte Terminal Cockpit erneut.",
                    bundle: .main,
                ),
            )
        }
    }

    private static func makePersistence(
        at databaseURL: URL,
    ) -> (persistence: SQLiteAppPersistence?, issue: CockpitStartupIssue?) {
        do {
            return try (SQLiteAppPersistence(databaseURL: databaseURL), nil)
        } catch {
            return (
                nil,
                CockpitStartupIssue(
                    title: String(localized: "Lokale Daten konnten nicht geöffnet werden", bundle: .main),
                    message: String(localized: "Die bestehende Cockpit-Datenbank bleibt unverändert; ", bundle: .main)
                        + String(localized: "es wird nicht so getan, als wäre der Workspace leer.", bundle: .main),
                    nextAction: String(
                        localized: "Sichere \(databaseURL.lastPathComponent), prüfe die Diagnose und ",
                        bundle: .main,
                    )
                        + String(localized: "stelle anschließend ein geprüftes Backup wieder her.", bundle: .main),
                ),
            )
        }
    }

    static func applicationSupportRoot() -> URL {
        if let explicit = ProcessInfo.processInfo.environment["TERMINAL_COCKPIT_APP_SUPPORT_PATH"],
           !explicit.isEmpty {
            return URL(fileURLWithPath: explicit, isDirectory: true)
        }
        let fileManager = FileManager.default
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base.appending(path: "Terminal Cockpit", directoryHint: .isDirectory)
    }
}

@MainActor
private func makeVoiceInputService(at applicationSupportRoot: URL) -> any VoiceInputService {
    RoutingVoiceInputService(
        cloud: SonioxVoiceInputService(credentials: SonioxCredentialStore()),
        local: AppleVoiceInputService(
            precisionModelDirectory: applicationSupportRoot
                .appending(path: "Models/WhisperKit", directoryHint: .isDirectory),
        ),
    )
}

struct SessionServices: Sendable {
    let catalog: SessionCatalog
    let commands: SessionCommandCoordinator
    let manager: LiveAccountRuntimeManager
    let orchestration: IsolatedOrchestrationRuntime
    let summaries: NativeSessionSummaryGenerator
}
