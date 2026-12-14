import AutomationDomain
import CoreDomain
import DesignSystem
import SwiftUI

/// Captures the user's project instruction and boundaries before AppShell creates any work package.
public struct MailWorkRequestEditor: View {
    public let message: MailMessageSnapshot
    public let projects: [MailWorkProjectOption]
    public let submit: @MainActor (MailWorkRequest) async throws -> Void
    public let cancel: @MainActor () -> Void
    @State private var draft: MailWorkRequestDraft
    @State private var errorText: String?
    @State private var isSubmitting = false

    public init(
        message: MailMessageSnapshot, projects: [MailWorkProjectOption],
        submit: @escaping @MainActor (MailWorkRequest) async throws -> Void, cancel: @escaping @MainActor () -> Void,
    ) {
        self.message = message
        self.projects = projects
        self.submit = submit
        self.cancel = cancel
        _draft = State(initialValue: MailWorkRequestDraft(
            message: message,
            projectID: projects.count == 1 ? projects[0].id : nil,
        ))
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Mail als Projektauftrag vorbereiten").font(.headline)
                source
                content
                Picker("Projekt", selection: $draft.projectID) {
                    Text("Projekt auswählen").tag(ProjectID?.none)
                    ForEach(projects) { project in Text(project.title).tag(Optional(project.id)) }
                }
                editor("Expliziter Nutzerauftrag", text: $draft.instruction)
                editor("Schreib- und Zugriffsgrenzen (eine pro Zeile)", text: $draft.boundaries)
                editor("Abnahmekriterien (eine pro Zeile)", text: $draft.criteria)
                Text("Der Auftrag wird pausiert in der Agenda vorbereitet. Dort kannst du ihn gezielt ausführen.")
                    .font(.caption).foregroundStyle(.secondary)
                if let errorText {
                    Text(errorText).font(.caption).foregroundStyle(CockpitSignal.actionText)
                }
                HStack {
                    Spacer()
                    Button("Abbrechen", action: cancel).disabled(isSubmitting)
                    Button("Auftrag vorbereiten", action: save).disabled(!draft.canSubmit || isSubmitting)
                }
            }.padding(24)
        }
        .frame(minWidth: 580, minHeight: 640)
    }

    private var source: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Quelle").font(.caption.weight(.semibold))
            Text("\(message.reference.sourceID.rawValue) · \(message.reference.accountID)")
            Text(message.subject).font(.subheadline.weight(.medium))
            Text(message.sender).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var content: some View {
        if message.contentAvailability == .available {
            VStack(alignment: .leading, spacing: 4) {
                Text(message.body ?? "").textSelection(.enabled)
                if message.bodyIsTruncated {
                    Text("Der Mailinhalt wurde für diesen Auftrag gekürzt.").font(.caption)
                }
                attachments
            }
        } else {
            Text("Der Mailinhalt ist nicht vollständig verfügbar. Ein Auftrag kann nicht vorbereitet werden.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var attachments: some View {
        if !message.attachments.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("Anhänge").font(.caption.weight(.semibold))
                ForEach(message.attachments) { attachment in
                    Text("\(attachment.name) · \(availability(attachment.availability))").font(.caption)
                }
            }
        }
    }

    private func editor(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold))
            TextEditor(text: text).frame(minHeight: 64).cockpitSignalTextField().accessibilityLabel(title)
        }
    }

    private func availability(_ value: MailAttachmentAvailability) -> String {
        switch value {
        case .available: "verfügbar"
        case .notDownloaded: "nicht geladen"
        case .unknown: "unbekannt"
        }
    }

    private func save() {
        guard !isSubmitting else { return }
        do {
            let request = try draft.request()
            isSubmitting = true
            Task {
                defer { isSubmitting = false }
                do { try await submit(request) }
                catch { errorText = error.localizedDescription }
            }
        } catch { errorText = error.localizedDescription }
    }
}
