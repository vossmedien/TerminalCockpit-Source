import CompanionAPI
import SwiftUI

/// Metadata-only inbox mirror. Opening a source is routed by the composing root, never by a local session guess.
struct CompanionInboxView: View {
    let openSource: (CompanionInboxEvent) -> Void
    @Environment(CompanionSync.self) private var sync
    @State private var filter = CompanionInboxFilter.decisions
    @State private var selected: CompanionInboxEvent?
    @State private var sourceToOpen: CompanionInboxEvent?
    @State private var bulkStatus: String?

    init(openSource: @escaping (CompanionInboxEvent) -> Void) {
        self.openSource = openSource
    }

    var body: some View {
        List {
            Section {
                Picker("Ansicht", selection: $filter) {
                    ForEach(CompanionInboxFilter.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("inbox.filter")
                syncState
            }
            Section {
                Button("Angezeigte gelesen", systemImage: "envelope.open") { updateBatch(.markRead) }
                    .disabled(!sync.canChangeInboxDisposition || visibleEvents.allSatisfy { $0.readAt != nil })
                Button("Erledigte archivieren", systemImage: "archivebox") { updateBatch(.archive) }
                    .disabled(!sync.canChangeInboxDisposition || visibleEvents.allSatisfy { !$0.isSourceResolved })
                Button("Alle ignorieren (\(sync.ignorableInboxCount))", systemImage: "eye.slash") {
                    bulkStatus = nil
                    Task {
                        bulkStatus = await sync.ignoreAllInbox()
                            ? "Der vorhandene Bestand wurde vom Mac bestätigt."
                            : sync.inboxActionMessage ?? "Der Bestand wurde nicht bestätigt. Bitte erneut versuchen."
                    }
                }
                .accessibilityIdentifier("inbox.ignoreAll")
                .disabled(!sync.canChangeInboxDisposition || sync.ignorableInboxCount == 0)
                if sync.isIgnoringAllInbox {
                    Label("Meldungen werden vom Mac bestätigt …", systemImage: "arrow.triangle.2.circlepath")
                } else if let bulkStatus {
                    Text(bulkStatus).font(.caption).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Nur der vorhandene Bestand wird ignoriert.\n"
                    + "Offene Fragen bleiben über „Ignoriert“ und „Wieder anzeigen“ erreichbar.")
            }
            Section {
                if visibleEvents.isEmpty {
                    Text("Keine Mitteilungen in dieser Ansicht.").foregroundStyle(.secondary)
                }
                ForEach(visibleEvents, id: \.eventID) { event in
                    Button { selected = event } label: { InboxRow(event: event) }
                        .buttonStyle(.plain)
                        .accessibilityHint("Details öffnen")
                }
            } header: {
                Text("Mitteilungen")
            }
            Section {
                DashboardLink(title: "Abschlüsse, Berichte und Verlauf im Dashboard", page: "arbeit")
            }
            .listRowBackground(Color.clear)
        }
        .signalList()
        .refreshable { await sync.refresh() }
        .sheet(item: $selected, onDismiss: {
            if let event = sourceToOpen {
                sourceToOpen = nil; openSource(event)
            }
        }, content: { event in
            NavigationStack {
                CompanionInboxDetail(event: event, openSource: { sourceToOpen = $0; selected = nil })
            }
        })
    }

    private var visibleEvents: [CompanionInboxEvent] {
        sync.inboxEvents(matching: filter)
    }

    private func updateBatch(_ disposition: CompanionInboxDisposition) {
        let captured = visibleEvents
        bulkStatus = nil
        Task {
            let accepted = await sync.updateInboxBatch(captured, to: disposition)
            bulkStatus = accepted ? "Angezeigter Bestand vom Mac bestätigt. Anzeige wird abgeglichen."
                : sync.inboxActionMessage ?? "Änderung noch nicht bestätigt."
        }
    }

    @ViewBuilder private var syncState: some View {
        if !sync.isMacOnline() {
            Label("Mac-Status nicht aktuell – Anzeige kann veraltet sein.", systemImage: "icloud.slash")
                .foregroundStyle(Theme.paper)
        } else if let error = sync.lastError {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.paper)
        } else if let message = sync.inboxActionMessage {
            Label(message, systemImage: "exclamationmark.circle").foregroundStyle(Theme.paper)
        }
    }
}

private struct InboxRow: View {
    let event: CompanionInboxEvent

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundStyle(tint).frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(event.presentationTitle).foregroundStyle(.primary).lineLimit(2)
                Text(event.presentationSubtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text(event.sourceStatusTitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if event.visibility != "normal" {
                Image(systemName: "eye.slash").foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        event.readAt == nil ? "bell.badge.fill" : "bell"
    }

    private var tint: Color {
        event.readAt == nil ? Theme.actionText : .secondary
    }
}

extension CompanionInboxEvent {
    var sourceStatusTitle: String {
        switch status.lowercased() {
        case "waiting": eventKind == "question" ? "Rückfrage offen" : "Wartet / blockiert"
        case "working": "In Arbeit"
        case "resolved", "verified", "completed": "Erledigt"
        case "superseded": "Ersetzt"
        case "failed": "Fehlgeschlagen"
        case "unknown": "Ausgang noch unklar"
        default: "Hinweis"
        }
    }

    var presentationTitle: String {
        guard eventID.hasPrefix("instruction|") else {
            return title == "companion.inbox.question" ? String(localized: "companion.inbox.question.title") : title
        }
        guard title == "companion.inbox.instruction" else { return title }
        return switch status.lowercased() {
        case "working", "waiting": String(localized: "companion.inbox.instruction.working")
        case "resolved", "verified", "completed": String(localized: "companion.inbox.instruction.delivered")
        case "failed": String(localized: "companion.inbox.instruction.failed")
        default: String(localized: "companion.inbox.instruction.unknown")
        }
    }

    var presentationSubtitle: String {
        eventID.hasPrefix("instruction|")
            ? String(localized: "companion.inbox.instruction.source")
            : sourceLabel
    }
}

struct CompanionInboxDetail: View {
    let event: CompanionInboxEvent
    let openSource: (CompanionInboxEvent) -> Void
    @Environment(CompanionSync.self) private var sync
    @State private var isUpdating = false
    @State private var actionStatus: String?

    var body: some View {
        Group {
            if let event = sync.inbox[event.eventID] {
                detail(event)
            } else {
                ContentUnavailableView(
                    "Meldung nicht mehr vorhanden", systemImage: "tray.and.arrow.down",
                    description: Text("Der aktuelle Abgleich enthält dieses Ereignis nicht mehr."),
                )
            }
        }
        .navigationTitle("Mitteilung")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func detail(_ event: CompanionInboxEvent) -> some View {
        List {
            Section("Quelle") {
                LabeledContent("Herkunft", value: event.presentationSubtitle)
                LabeledContent("Status", value: event.sourceStatusTitle)
                if event.sessionID != nil {
                    Button("Quelle öffnen", systemImage: "arrow.up.right.square") { openSource(event) }
                }
            }
            Section("Zeit") {
                LabeledContent("Aktualisiert", value: event.updatedAt.formatted(date: .abbreviated, time: .shortened))
                if let snoozed = event.snoozedUntil {
                    LabeledContent("Wiedervorlage", value: snoozed.formatted(date: .abbreviated, time: .shortened))
                }
            }
            Section {
                Group {
                    if event.visibility == "normal" {
                        Button("Diese Meldung ignorieren", systemImage: "eye.slash") { update(.ignore) }
                    } else {
                        Button("Wieder anzeigen", systemImage: "eye") { update(.restore) }
                    }
                    Button(event.readAt == nil ? "Als gelesen markieren" : "Als ungelesen markieren") {
                        update(event.readAt == nil ? .markRead : .markUnread)
                    }
                    if event.visibility != "archived" {
                        Button("Archivieren", systemImage: "archivebox") { update(.archive) }
                    }
                }
                .disabled(isUpdating || !sync.canChangeInboxDisposition)
            } footer: {
                actionState
            }
        }
    }

    @ViewBuilder private var actionState: some View {
        if isUpdating {
            Label("Änderung wird vom Mac bestätigt …", systemImage: "arrow.triangle.2.circlepath")
        } else if let actionStatus {
            Label(actionStatus, systemImage: "exclamationmark.circle").foregroundStyle(Theme.paper)
        } else if !sync.isMacOnline() {
            Label("Mac-Status nicht aktuell – noch keine Änderung gesendet.", systemImage: "icloud.slash")
        } else if let error = sync.lastError {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.paper)
        } else if !sync.canChangeInboxDisposition {
            Label("Mitteilungsaktionen sind noch nicht verfügbar.", systemImage: "lock")
        } else {
            Text(
                """
                Änderungen werden erst nach Bestätigung durch den Mac dauerhaft sichtbar. \
                Lesen und Archivieren ändern keinen Auftrag.
                """,
            )
        }
    }

    private func update(_ disposition: CompanionInboxDisposition) {
        guard let current = sync.inbox[event.eventID], !isUpdating else { return }
        isUpdating = true
        actionStatus = nil
        Task {
            let accepted = await sync.updateInbox(current, to: disposition)
            actionStatus = accepted
                ? "Vom Mac bestätigt. Anzeige wird abgeglichen."
                : sync.inboxActionMessage ?? "Die Änderung wurde nicht bestätigt."
            isUpdating = false
        }
    }
}

extension CompanionInboxEvent: @retroactive Identifiable {
    public var id: String {
        eventID
    }
}
