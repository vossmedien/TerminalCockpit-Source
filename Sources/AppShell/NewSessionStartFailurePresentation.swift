import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ReleaseChannelFeature
import SessionFeature

/// Reconciles a start without a launch journal entry. The durable claim precedes every launch effect
/// and journal rows are never deleted, so the missing row proves that nothing was started.
enum NewSessionStartRecovery {
    typealias Phase = OrchestrationChatMessage.SessionStart.Phase

    static let interruptedDetail = "Prüfung durch Neustart abgebrochen; es wurde nichts gestartet."

    /// A manual start is proven by its tile instead, and a waiting start reported a launch that must be matched.
    static func withoutLaunchRecord(phase: Phase, isManual: Bool) -> (phase: Phase, detail: String)? {
        if phase == .admitting {
            return (.failed, "Aufnahme unterbrochen; noch keine Bewertung. Dieselbe Aufgabe erneut versuchen.")
        }
        guard !isManual, [.assessing, .unknown].contains(phase) else { return nil }
        return (.failed, interruptedDetail)
    }
}

/// Presentation only: persisted phases, original errors and launch identities remain untouched.
struct NewSessionStartFailurePresentation {
    typealias Phase = OrchestrationChatMessage.SessionStart.Phase
    enum Cause: Equatable { case prerequisiteUnknown, account, reserve, quota, project, interrupted, unknown }

    let phase: Phase
    let originalDetail: String

    init(_ intake: OrchestrationChatMessage.SessionStart?) {
        phase = intake?.phase ?? .unknown
        originalDetail = intake?.detail ?? ""
    }

    /// Text is the only cause evidence in legacy records. Recognize known errors exactly;
    /// do not infer a particular failed guard from the shared permissionChanged description.
    var cause: Cause {
        switch originalDetail {
        case OrchestrationError.permissionChanged.localizedDescription:
            .prerequisiteUnknown
        case SessionCommandError.accountUnavailable.localizedDescription:
            .account
        case SessionCommandError.workReserveReached.localizedDescription:
            .reserve
        // Coordinator and start-account quota checks share this error, so it cannot name the account.
        case OrchestrationError.quotaRestricted.localizedDescription:
            .quota
        case NewSessionTaskRequest.Failure.wrongProject.localizedDescription:
            .project
        case NewSessionStartRecovery.interruptedDetail:
            .interrupted
        default:
            .unknown
        }
    }

    var title: String {
        switch phase {
        case .admitting: String(localized: "Auftrag wird gespeichert", bundle: .main)
        case .queued: String(localized: "Sessionstart vorgemerkt", bundle: .main)
        case .assessing: String(localized: "Sessionstart wird geprüft", bundle: .main)
        case .waiting: String(localized: "Sessionstart wird abgeglichen", bundle: .main)
        case .succeeded: String(localized: "Sessionstart bestätigt", bundle: .main)
        case .failed: String(localized: "Session konnte nicht starten", bundle: .main)
        case .unknown: String(localized: "Sessionstart ungeklärt", bundle: .main)
        }
    }

    var summary: String {
        switch phase {
        case .failed: failureSummary
        case .unknown:
            String(
                localized: "Ob die Session gestartet wurde, ist noch nicht bestätigt. Der Auftrag bleibt gespeichert.",
                bundle: .main,
            )
        case .waiting:
            String(
                localized: """
                Der bestehende Auftrag wird abgeglichen. Den bisherigen Startstatus findest du in den \
                technischen Details.
                """,
                bundle: .main,
            )
        case .succeeded:
            // A manual start may only have placed its tile; native task acceptance can still be pending.
            String(
                localized: """
                Die Session ist vorhanden. Den Fortschritt und die Aufgabenannahme in dieser Session prüfen.
                """,
                bundle: .main,
            )
        default:
            String(
                localized: """
                Der Auftrag bleibt im Hintergrund erhalten. Die Startvoraussetzungen werden vor dem Start \
                geprüft.
                """,
                bundle: .main,
            )
        }
    }

    private var failureSummary: String {
        switch cause {
        case .prerequisiteUnknown:
            String(
                localized: """
                Eine Startvoraussetzung konnte nicht bestätigt werden. Welche Prüfung scheiterte, wurde \
                nicht gespeichert.
                """,
                bundle: .main,
            )
        case .account:
            String(localized: "Das für diesen Auftrag gewählte Konto ist nicht verfügbar.", bundle: .main)
        case .reserve:
            String(localized: "Die Kontingentreserve blockiert neue Arbeit für das gewählte Konto.", bundle: .main)
        case .quota:
            String(
                localized: """
                Eine Kontingentreserve hat die Arbeit gesperrt. Ob das gewählte Konto oder das \
                Orchestrator-Konto betroffen war, wurde nicht gespeichert.
                """,
                bundle: .main,
            )
        case .project:
            String(localized: "Die Projektzuordnung des Starts stimmt nicht mit dem Auftrag überein.", bundle: .main)
        case .interrupted:
            String(
                localized: "Ein Neustart der App hat die Prüfung abgebrochen. Es wurde nichts gestartet.",
                bundle: .main,
            )
        case .unknown:
            String(
                localized: """
                Die genaue Ursache ist aus dem gespeicherten Fehler nicht belegbar. Der Originalauftrag \
                bleibt erhalten.
                """,
                bundle: .main,
            )
        }
    }

    var nextStep: String? {
        switch phase {
        case .failed:
            switch cause {
            case .reserve:
                String(
                    localized: """
                    Unter Accounts Kontingent und Reserve prüfen. Nach Freigabe derselben \
                    Startvoraussetzungen kann dieser Auftrag erneut geprüft werden.
                    """,
                    bundle: .main,
                )
            case .quota:
                String(
                    localized: """
                    Unter Accounts Kontingent und Reserve des gewählten Kontos und des Orchestrator-Kontos \
                    prüfen. Danach denselben Auftrag erneut prüfen lassen.
                    """,
                    bundle: .main,
                )
            case .project:
                String(
                    localized: """
                    Projekt und Arbeitsordner prüfen. Den gespeicherten Auftrag erst danach erneut prüfen \
                    lassen.
                    """,
                    bundle: .main,
                )
            case .interrupted:
                String(localized: "Denselben Auftrag erneut prüfen lassen oder den Hinweis schließen.", bundle: .main)
            default:
                String(
                    localized: """
                    Projektstatus und unter Accounts die Verbindung sowie Arbeitsverfügbarkeit des gewählten \
                    Kontos prüfen. Danach denselben Auftrag erneut prüfen lassen.
                    """,
                    bundle: .main,
                )
            }
        case .unknown, .waiting:
            String(
                localized: """
                Bestehende Sessions und diesen Auftrag abgleichen. Keinen zweiten Start auslösen, solange \
                der Ausgang offen ist.
                """,
                bundle: .main,
            )
        default: nil
        }
    }

    var canRetry: Bool {
        phase == .failed
    }

    var isWorking: Bool {
        [.admitting, .queued, .assessing, .waiting].contains(phase)
    }

    var symbol: String {
        switch phase {
        case .succeeded: "checkmark.circle"
        case .failed: "exclamationmark.circle"
        case .unknown: "questionmark.circle"
        default: "clock"
        }
    }
}
