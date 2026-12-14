import CoreDomain
import Foundation

extension CockpitRootView {
    /// The Cockpit's own parts the coordinator changes with Cockpit actions, never by a message to a
    /// session: Jev's state for `jev_einstellen`.
    func cockpitInternalInventory() -> String {
        let settings = CockpitJev.shared.settings
        let state = !settings.enabled ? "aus" : (settings.steeringEnabled ? "greift ein" : "beobachtet (Schatten)")
        let sites = DecisionSite.allCases.filter(settings.liveSites.contains).map(\.rawValue).joined(separator: ", ")
        let projects = settings.allProjects ? "alle" : settings.projects.sorted().joined(separator: ", ")
        return """

        Cockpit-intern (nur per Cockpit-Aktion, nie als nachricht an eine Session):
        - Jev, Entscheidungsinstanz des Cockpits: \(state), Notaus \(settings.emergencyStop ? "an" : "aus"), \
        Live-Stellen \(sites.isEmpty ? "keine" : sites), Projekte \(projects.isEmpty ? "keine" : projects)
        """
    }

    /// The provider a session line of the inventory names.
    static func inventoryProvider(of session: WorkspaceSession) -> String {
        if session.isClaudeSession {
            return "claude"
        }
        return session.account.lowercased().contains("deepseek") ? "deepseek" : "codex"
    }
}
