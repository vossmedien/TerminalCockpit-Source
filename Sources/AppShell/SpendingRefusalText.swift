import CoreDomain
import Foundation
import PersistenceAPI

enum SpendingRefusalText {
    static func message(
        _ refusal: SpendingRefusal, settings: OrchestrationSettings, project: PersistedProject,
    ) -> String {
        let core = reason(refusal, settings: settings, project: project)
        return core + " " + String(localized: "Nichts gestartet.", bundle: .main)
    }

    private static func reason(
        _ refusal: SpendingRefusal, settings _: OrchestrationSettings, project: PersistedProject,
    ) -> String {
        switch refusal {
        case .noProfile:
            String(
                localized: """
                Spar-Modus ohne bestätigtes Profil: kein günstiger Worker verfügbar. In den Einstellungen \
                ein Profil wählen oder den Spar-Modus ausschalten.
                """, bundle: .main,
            )
        case let .notConfirmed(model, detail):
            String(
                localized: """
                Spar-Modus: Profil \(model ?? "-") ist nicht bestätigt (\(detail)). Ein Profil wählen, das \
                der Katalog des Kontos trägt, oder den Spar-Modus ausschalten.
                """, bundle: .main,
            )
        case let .aboveProfile(model, profile):
            String(
                localized: """
                Spar-Modus: \(model ?? "-") liegt über dem Profil \(profile). Der Lead soll den Auftrag \
                zerlegen oder das Profil wählen; ein teurerer Lauf braucht die einmalige Freigabe des Nutzers.
                """, bundle: .main,
            )
        case let .effortAboveProfile(effort, profile):
            String(
                localized: """
                Spar-Modus: Denkstufe \(effort ?? "-") liegt über dem Profil (\(profile)). Niedrigere Stufe \
                wählen oder den Auftrag zerlegen.
                """, bundle: .main,
            )
        default:
            boundaryReason(refusal, project: project)
        }
    }

    /// Class, account and data refusals: the remaining reasons, each with its own alternative.
    private static func boundaryReason(_ refusal: SpendingRefusal, project: PersistedProject) -> String {
        switch refusal {
        case let .classAboveProfile(taskClass, maximum):
            String(
                localized: """
                Spar-Modus: Aufgabenklasse \(taskClass.rawValue) über dem Profil (\(maximum.rawValue)). \
                Auftrag teilen oder den Spar-Modus für diesen Auftrag ausschalten.
                """, bundle: .main,
            )
        case let .accountNotPermitted(_, account):
            String(
                localized: """
                Spar-Modus: Konto \(account?.rawValue.uuidString ?? "-") ist für das Profil nicht zugelassen. \
                Ein passendes Konto wählen oder das Profil anpassen.
                """, bundle: .main,
            )
        case let .dataClassAboveCeiling(dataClass, ceiling):
            String(
                localized: """
                Spar-Modus: Datenklasse \(dataClass.rawValue) liegt über der Datengrenze des Profils \
                (\(ceiling.rawValue)). Ein Profil mit passender Grenze wählen.
                """, bundle: .main,
            )
        case let .dataClassLocked(dataClass):
            String(
                localized: """
                Spar-Modus: Projekt \(project.name) ist als \(dataClass.rawValue) eingestuft und nicht \
                freigegeben. Der Nutzer kann genau dieses Projekt für externe Anbieter freigeben.
                """, bundle: .main,
            )
        default:
            dataReason(refusal)
        }
    }

    /// The two data-policy refusals, in their own step so the switch above stays readable.
    private static func dataReason(_ refusal: SpendingRefusal) -> String {
        switch refusal {
        case let .freeModelNotAllowed(dataClass, model):
            String(
                localized: """
                Spar-Modus: \(model ?? "Das Modell") ist kostenlos und darf \(dataClass.rawValue) nicht sehen. \
                Ein bezahltes Modell mit erfasster Policy wählen.
                """, bundle: .main,
            )
        case let .dataPolicyNotAllowed(dataClass, policy):
            String(
                localized: """
                Spar-Modus: Datenpolicy \(policy.rawValue) ist für \(dataClass.rawValue) nicht zugelassen. \
                Ein Modell mit erfasster, passender Policy wählen.
                """, bundle: .main,
            )
        default:
            ""
        }
    }
}
