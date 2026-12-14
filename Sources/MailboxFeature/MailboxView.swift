import AutomationDomain
import DesignSystem
import SwiftUI

public struct MailboxView: View {
    @ObservedObject private var controller: MailboxController

    public init(controller: MailboxController) {
        self.controller = controller
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            MailboxFilterBar(controller: controller)
            status
            searchStatus
            results
            if let message = controller.focusedMessage {
                detail(message).cockpitSignalCard()
            }
        }
        .foregroundStyle(CockpitSignal.paper)
        .padding(.horizontal, CockpitSpacing.large)
        .padding(.vertical, CockpitSpacing.medium)
        .task { controller.loadPrograms() }
    }

    @ViewBuilder private var results: some View {
        if controller.selectedSourceID == nil {
            CockpitSignalEmptyState(
                String(localized: "Mailprogramm auswählen", bundle: .main), systemImage: "envelope",
                message: String(
                    localized: "Die Suche liest nur; sie sendet, verschiebt und löscht keine Mail.", bundle: .main,
                ),
            )
        } else if controller.searchResult?.messages.isEmpty == true {
            CockpitSignalEmptyState(
                String(localized: "Keine Treffer", bundle: .main), systemImage: "envelope.badge",
                message: String(
                    localized: "Keine Treffer für diese Suchfelder. Prüfe auch die gespeicherte Absenderadresse.",
                    bundle: .main,
                ),
            )
        } else {
            List(controller.results, id: \.reference) { message in
                Button { controller.focus(message) } label: { MessageRow(message: message) }
                    .buttonStyle(CockpitRowButtonStyle())
                    .cockpitSignalSelection(controller.focusedMessage?.reference == message.reference)
            }
            .scrollContentBackground(.hidden)
        }
    }

    @ViewBuilder private var searchStatus: some View {
        if let result = controller.searchResult {
            HStack(spacing: CockpitSpacing.xSmall) {
                Text("Treffer:")
                Text(result.messages.count, format: .number)
                Spacer()
                Text(result.observedAt, format: .dateTime.hour().minute())
                    .foregroundStyle(CockpitSignal.secondary)
            }.font(.callout)
            Group {
                switch result.completeness {
                case .complete:
                    Text("Die ausgewählten Postfächer wurden vollständig durchsucht.")
                case .partial:
                    Text("Die Suche ist unvollständig. Weitere passende Nachrichten können fehlen.")
                case .unknown:
                    Text("Die Mailquelle hat keine Suchabdeckung gemeldet.")
                }
            }.font(.caption).foregroundStyle(CockpitSignal.secondary)
            ForEach(result.coverageIssues, id: \.self) { issue in
                Text(coverageDetail(issue)).font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch controller.state {
        case .accessDenied, .unavailable, .unsupportedAccount, .failed:
            Text(controller.statusDetail ?? "Die Mailquelle ist nicht verfügbar.")
                .font(.callout).foregroundStyle(CockpitSignal.actionText)
        case .loading: ProgressView()
        default: EmptyView()
        }
    }

    private func detail(_ message: MailMessageSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(message.subject).font(.cockpitSignal(.headline))
            Text(message.sender).font(.subheadline)
            sourceLocation(message)
            if let receivedAt = message.receivedAt {
                Text(receivedAt, format: .dateTime.day().month().year().hour().minute())
            } else {
                Text("Empfangsdatum unbekannt")
            }
            messageContent(message)
            HStack(spacing: CockpitSpacing.small) {
                Button("Als Arbeitsauftrag") { controller.createWorkPackage(from: message) }
                    .disabled(!controller.canDispatchFocusedMessage)
                Button("Einplanen") { controller.schedule(message: message) }
                    .disabled(!controller.canDispatchFocusedMessage)
            }.buttonStyle(CockpitSignalCapsuleButtonStyle())
        }
    }

    private func messageContent(_ message: MailMessageSnapshot) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if message.contentAvailability == .metadataOnly {
                    Text("Inhalt wurde noch nicht geladen.")
                } else if message.contentAvailability == .unavailable {
                    Text("Inhalt ist in Mail nicht verfügbar.")
                } else {
                    Text(message.body ?? "").frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    if message.bodyIsTruncated {
                        Text("Der angezeigte Nachrichtentext ist gekürzt.")
                    }
                }
                if message.contentAvailability != .metadataOnly {
                    Text("Anhänge (maximal 32):")
                    if message.attachments.isEmpty {
                        Text("Mail hat keine Anhänge gemeldet.")
                    }
                    ForEach(message.attachments) { attachment in
                        HStack {
                            Text(attachment.name).lineLimit(1)
                            Text(attachmentDetail(attachment.availability)).foregroundStyle(CockpitSignal.secondary)
                        }.font(.caption)
                    }
                }
            }
        }.frame(maxHeight: 220)
    }

    private func sourceLocation(_ message: MailMessageSnapshot) -> some View {
        let account = controller.catalog?.accounts.first { $0.id == message.reference.accountID }
        let mailbox = controller.catalog?.mailboxes.first { $0.id == message.reference.mailboxID }
        return HStack {
            Text(controller.catalog?.source.displayName ?? "")
            if let account {
                Text(account.name)
            } else {
                Text("Unbekanntes Konto")
            }
            if let mailbox {
                Text(mailbox.path.joined(separator: " › "))
            } else {
                Text("Unbekanntes Postfach")
            }
        }.font(.caption).foregroundStyle(CockpitSignal.secondary)
    }

    private func attachmentDetail(_ availability: MailAttachmentAvailability) -> LocalizedStringKey {
        switch availability {
        case .available: "In Mail verfügbar"
        case .notDownloaded: "Nicht heruntergeladen"
        case .unknown: "Verfügbarkeit unbekannt"
        }
    }

    private func coverageDetail(_ issue: MailSearchCoverageIssue) -> LocalizedStringKey {
        switch issue {
        case .adapterDidNotReportCoverage: "Die Mailquelle hat keine Suchabdeckung gemeldet."
        case .unreadableAccount: "Mindestens ein Konto konnte nicht gelesen werden."
        case .unreadableMailbox: "Mindestens ein Postfach konnte nicht stabil gelesen werden."
        case .accountEnumerationTruncated: "Die Kontoliste wurde begrenzt."
        case .mailboxEnumerationTruncated: "Die Postfachliste wurde begrenzt."
        case .hierarchyTruncated: "Die Postfachhierarchie wurde begrenzt."
        case .messageEnumerationTruncated: "Die Zahl der durchsuchten Nachrichten wurde begrenzt."
        case .resultLimitReached: "Weitere Treffer liegen außerhalb der Ergebnisgrenze."
        case .missingReceivedDate: "Mindestens einem Treffer fehlt das Empfangsdatum."
        case .latestTie: "Mehrere passende Nachrichten haben dasselbe neueste Empfangsdatum."
        }
    }
}

private struct MessageRow: View {
    let message: MailMessageSnapshot
    var body: some View {
        VStack(alignment: .leading) {
            Text(message.subject).lineLimit(1)
            Text(message.sender).font(.caption).foregroundStyle(CockpitSignal.secondary).lineLimit(1)
            if let receivedAt = message.receivedAt {
                Text(receivedAt, format: .dateTime.day().month().year().hour().minute())
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            } else {
                Text("Empfangsdatum unbekannt").font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
        }
    }
}
