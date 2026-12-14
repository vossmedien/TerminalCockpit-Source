import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// `jev_einstellen`: changes Jev in place, as its settings page does, only on the user's own
    /// request (the direct chat or their typed "@o") that names Jev: a tile's text in the prompt
    /// must not talk the coordinator into it. The receipt states what Jev does now and is the reply
    /// in the chat; nothing is sent to a project session (ADR 0027).
    func changeJev(_ action: OrchestratorAction, context: ActionContext) throws -> String {
        guard context.origin == nil || context.userDirected else {
            throw NativeControlError(String(
                localized: "Jev nur auf ausdrücklichen Auftrag im direkten Chat.",
                bundle: .main,
            ))
        }
        let words = userWords(context) ?? ""
        guard ["jev", "jevs"].contains(where: { OrchestratorRouting.mentions($0, in: words) })
            || confirmedAfterRefusal("jev", context: context)
        else {
            throw NativeControlError(String(
                localized: """
                Jev nicht geändert: Jev kommt in deinem Auftrag nicht vor. Soll ich Jev wirklich ändern? \
                Antworte mit „ja“.
                """,
                bundle: .main,
            ))
        }
        guard let change = action.jev, !change.isEmpty else {
            throw NativeControlError(String(localized: "Jev-Änderung fehlt oder ist leer.", bundle: .main))
        }
        let jev = CockpitJev.shared
        let next: DecisionSettings
        do {
            next = try change.applied(
                to: jev.settings, knownProjects: jev.knownProjects.union(projectController.projects.map(\.name)),
            )
        } catch {
            throw NativeControlError(Self.jevFailure(error))
        }
        jev.update { $0 = next }
        let receipt = Self.jevReceipt(jev.settings)
        CockpitOrchestrationLog.logger.notice("jev settings changed on the user's request in the chat")
        // The reply to the direct chat or to "@o" carries the receipt into the chat once.
        return receipt
    }

    static func jevReceipt(_ settings: DecisionSettings) -> String {
        let projects = settings.allProjects
            ? String(localized: "allen Projekten", bundle: .main)
            : settings.projects.isEmpty
            ? String(localized: "keinem Projekt", bundle: .main)
            : settings.projects.sorted().joined(separator: ", ")
        let sites = DecisionSite.allCases.filter(settings.liveSites.contains).map(CockpitJev.siteTitle)
            .joined(separator: ", ")
        var text = if !settings.enabled {
            String(localized: "Jev ist aus.", bundle: .main)
        } else if settings.steeringEnabled, !settings.liveSites.isEmpty {
            String(localized: "Jev greift ein in \(projects); Stellen: \(sites).", bundle: .main)
        } else {
            String(localized: "Jev beobachtet nur, in \(projects).", bundle: .main)
        }
        if settings.emergencyStop {
            text += " " + String(localized: "Notaus ist an: Jev bleibt gestoppt.", bundle: .main)
        }
        return text
    }

    private static func jevFailure(_ error: DecisionSettingsChange.Failure) -> String {
        switch error {
        case let .unknownProject(title):
            String(localized: "Unbekanntes Projekt „\(title)“; Jev kennt nur Projekte des Cockpits.", bundle: .main)
        case .noProject:
            String(localized: "Jev greift nur mit mindestens einem Projekt ein; nenne es.", bundle: .main)
        case .nothingToChange:
            String(localized: "Jev-Änderung fehlt oder ist leer.", bundle: .main)
        }
    }
}
