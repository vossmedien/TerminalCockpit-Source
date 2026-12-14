import AppShell
import Diagnostics
import MacIntegration
import PersistenceAPI

enum AppRuntimePreparation: Sendable {
    case blocked(CockpitStartupIssue)
    case ready(
        instanceLock: ApplicationInstanceLock,
        persistence: (any AppPersistence)?,
        startupIssue: CockpitStartupIssue?,
        diagnostics: DiagnosticStore?,
        sessionServices: SessionServices?,
        launchMarker: LaunchMarkerStore,
        previousLaunchCrashed: Bool,
    )
}
