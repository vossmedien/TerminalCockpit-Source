import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// The user-facing text of a project error. The project's own placement and the folder of a
/// relocation are different causes, so they keep their own cases without one long switch.
extension CockpitProjectController {
    func message(for error: Error) -> String {
        if let relocation = error as? ProjectRelocationError {
            return relocationMessage(for: relocation)
        }
        return projectMessage(for: error)
    }

    private func relocationMessage(for error: ProjectRelocationError) -> String {
        switch error {
        case .missing: String(localized: "Der neue Ordner wurde nicht gefunden.", bundle: .main)
        case .notDirectory: String(localized: "Der neue Pfad ist kein Ordner.", bundle: .main)
        case .notAFileURL: String(
                localized: "Nur lokale Ordner können als Projekt verwendet werden.",
                bundle: .main,
            )
        case .unreadable: String(
                localized: "Der neue Ordner ist nicht lesbar. Prüfe die macOS-Zugriffsrechte.",
                bundle: .main,
            )
        }
    }

    private func projectMessage(for error: Error) -> String {
        switch error {
        case ProjectLocationError.missing: String(
                localized: "Der ausgewählte Ordner wurde nicht gefunden.",
                bundle: .main,
            )
        case ProjectLocationError.notAFileURL: String(
                localized: "Nur lokale Ordner können als Projekt verwendet werden.",
                bundle: .main,
            )
        case ProjectLocationError.notDirectory: String(
                localized: "Bitte wähle einen Ordner und keine Datei aus.",
                bundle: .main,
            )
        case ProjectLocationError.unreadable: String(
                localized: "Der Ordner ist nicht lesbar. Prüfe die macOS-Zugriffsrechte.",
                bundle: .main,
            )
        case ProjectCatalogError.duplicatePath: String(
                localized: "Dieser Ordner gehört bereits zu einem anderen Projekt.",
                bundle: .main,
            )
        case ProjectCatalogError.emptyName: String(localized: "Der Projektname darf nicht leer sein.", bundle: .main)
        case ProjectCatalogError.notFound: String(localized: "Das Projekt existiert nicht mehr.", bundle: .main)
        case ProjectCatalogError.notRelocatable: String(
                localized: "Der Ordner der projektunabhängigen Chats lässt sich nicht verlegen.",
                bundle: .main,
            )
        default: error.localizedDescription
        }
    }
}
