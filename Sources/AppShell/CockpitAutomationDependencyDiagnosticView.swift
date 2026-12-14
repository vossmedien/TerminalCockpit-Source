import AutomationDomain
import MailboxFeature
import ReleaseChannelFeature
import SchedulingFeature
import SwiftUI

struct AutomationDependencyDiagnosticView: View {
    let scheduling: SchedulingController
    let mailbox: MailboxController?

    var body: some View {
        if let mailbox {
            MailboxBoundDependencyDiagnosticView(scheduling: scheduling, mailbox: mailbox)
        } else {
            AutomationDependencyDiagnosticContent(
                evidence: .capture(scheduling: scheduling, mailbox: nil, now: Date()),
            )
        }
    }
}

private struct MailboxBoundDependencyDiagnosticView: View {
    let scheduling: SchedulingController
    @ObservedObject var mailbox: MailboxController

    var body: some View {
        AutomationDependencyDiagnosticContent(evidence: .capture(scheduling: scheduling, mailbox: mailbox, now: Date()))
    }
}

private struct AutomationDependencyDiagnosticContent: View {
    let evidence: CockpitAutomationDependencyDiagnostics

    var body: some View {
        DisclosureGroup(String(localized: "Diagnose der Automationsquellen", bundle: .main)) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(String(
                        localized: "Gespeicherte Zustände belegen keine aktuelle Erreichbarkeit.",
                        bundle: .main,
                    ))
                    .font(.caption).foregroundStyle(.secondary)
                    mailSelection
                    storedRuns
                    DependencyDiagnosticView(snapshot: evidence.snapshot)
                    HStack {
                        Text(String(localized: "Anzeige erfasst am", bundle: .main))
                        Text(evidence.snapshot.capturedAt, format: .dateTime.day().month().year().hour().minute())
                    }.font(.caption2).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 260)
        }
        .padding(.horizontal)
        .accessibilityIdentifier("automation.dependencyDiagnostics")
    }

    private var mailSelection: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(String(localized: "Ausgewählte Mailquelle", bundle: .main)).font(.caption.weight(.semibold))
            Text(evidence.sourceName ?? evidence.sourceID ?? String(
                localized: "Keine Quelle ausgewählt",
                bundle: .main,
            ))
            .font(.caption).textSelection(.enabled)
            if let account = evidence.accountID {
                Text(account).font(.caption2).textSelection(.enabled)
            }
            if let mailbox = evidence.mailboxID {
                Text(mailbox).font(.caption2).textSelection(.enabled)
            }
            Text(String(localized: "Gespeicherter Readerzustand", bundle: .main)).font(.caption2)
            Text(readerState).font(.caption).foregroundStyle(.secondary)
            if let reference = evidence.historicalMailReference {
                Text(String(localized: "Historischer Mailbeleg", bundle: .main)).font(.caption2)
                Text(reference.accountID).font(.caption2).textSelection(.enabled)
                Text(reference.mailboxID).font(.caption2).textSelection(.enabled)
                Text(reference.id).font(.caption2).textSelection(.enabled)
                if let date = evidence.historicalMailReadAt {
                    Text(date, format: .dateTime.day().month().year().hour().minute())
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var storedRuns: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(String(localized: "Gespeicherte Laufzustände", bundle: .main)).font(.caption.weight(.semibold))
            if evidence.runs.isEmpty {
                Text(String(localized: "Noch keine gespeicherten Läufe vorhanden.", bundle: .main)).font(.caption)
            }
            ForEach(evidence.runs) { run in
                VStack(alignment: .leading, spacing: 2) {
                    Text(run.title).font(.caption.weight(.semibold)).lineLimit(2)
                    Text(runState(run.status)).font(.caption)
                    Text(run.id).font(.caption2).textSelection(.enabled)
                    if let receipt = run.receiptID {
                        Text(receipt).font(.caption2).textSelection(.enabled)
                    }
                    if let date = run.updatedAt {
                        Text(date, format: .dateTime.day().month().year().hour().minute()).font(.caption2)
                    }
                }
            }
            if evidence.runsAreLimited {
                Text(String(localized: "Angezeigt werden höchstens sechs gespeicherte Läufe.", bundle: .main))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var readerState: String {
        switch evidence.readerState {
        case .idle: String(localized: "Noch keine Abfrage", bundle: .main)
        case .loading: String(localized: "Abfrage läuft", bundle: .main)
        case .ready: String(localized: "Bereit gemeldet; Aktualität nicht belegt", bundle: .main)
        case .accessDenied: String(localized: "Zugriff verweigert gemeldet", bundle: .main)
        case .unavailable: String(localized: "Nicht verfügbar gemeldet", bundle: .main)
        case .unsupportedAccount: String(localized: "Nicht unterstütztes Konto gemeldet", bundle: .main)
        case .failed: String(localized: "Lesefehler gemeldet", bundle: .main)
        case nil: String(localized: "Noch kein Readerzustand vorhanden", bundle: .main)
        }
    }

    private func runState(_ state: ScheduledRun.Status) -> String {
        switch state {
        case .claimed, .waiting, .sending, .queued, .accepted: pendingRunState(state)
        case .working: String(localized: "In Arbeit", bundle: .main)
        case .resultSubmitted: String(localized: "Ergebnis vorgelegt", bundle: .main)
        case .verified: String(localized: "Verifiziert", bundle: .main)
        case .missed: String(localized: "Verpasst", bundle: .main)
        case .failed: String(localized: "Fehlgeschlagen", bundle: .main)
        case .cancelled: String(localized: "Abgebrochen", bundle: .main)
        case .deliveryUnknown: String(localized: "Zustellung unklar", bundle: .main)
        }
    }

    private func pendingRunState(_ state: ScheduledRun.Status) -> String {
        switch state {
        case .claimed: String(localized: "Vorbereitet", bundle: .main)
        case .waiting: String(localized: "Wartet", bundle: .main)
        case .sending: String(localized: "Wird zugestellt", bundle: .main)
        case .queued: String(localized: "In Warteschlange", bundle: .main)
        case .accepted: String(localized: "Angenommen", bundle: .main)
        default: String(localized: "Unbekannt", bundle: .main)
        }
    }
}
