import CockpitInboxFeature
import DesignSystem
import ProjectFeature
import SwiftUI

/// Fills empty drafting fields only. Selection and saving never dispatch work or change its owner.
struct WorkRequestTemplatePicker: View {
    @StateObject private var controller = WorkRequestTemplateComposition.controller()
    @Binding var boundaries: String
    @Binding var criteria: String
    @Binding var expectedReturn: String
    @State private var selectedID: UUID?
    @State private var savedName = ""
    @State private var notice: String?

    var body: some View {
        DisclosureGroup(String(localized: "Auftragsvorlagen", bundle: .main)) {
            VStack(alignment: .leading, spacing: 8) {
                Picker(String(localized: "Vorlage", bundle: .main), selection: $selectedID) {
                    Text(String(localized: "Vorlage auswählen", bundle: .main)).tag(UUID?.none)
                    ForEach(available) { template in
                        Text(template.name).tag(Optional(template.id))
                    }
                }
                if let selected {
                    preview(selected)
                    Button(String(localized: "Leere Felder ergänzen", bundle: .main)) { apply(selected) }
                        .buttonStyle(CockpitSignalCapsuleButtonStyle())
                        .disabled(!hasEmptyField)
                }
                TextField(String(localized: "Name für eigene Vorlage", bundle: .main), text: $savedName)
                Button(String(localized: "Diese Auftragsfelder als Vorlage speichern", bundle: .main)) {
                    save()
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
                .disabled(controller.isLoading || controller.isSaving || savedName
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let notice {
                    Text(notice).font(.caption).foregroundStyle(CockpitSignal.secondary).textSelection(.enabled)
                }
            }
            .padding(.top, 6)
        }
        .accessibilityIdentifier("workRequest.templates")
        .task {
            do { try await controller.load() }
            catch { notice = message(error) }
        }
    }

    private var available: [WorkRequestTemplate] {
        WorkRequestTemplateDefaults.templates + controller.templates
    }

    private var selected: WorkRequestTemplate? {
        available.first { $0.id == selectedID }
    }

    private var hasEmptyField: Bool {
        [boundaries, criteria, expectedReturn].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func preview(_ template: WorkRequestTemplate) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(template.writeBoundaries.joined(separator: "\n"))
            Text(template.acceptanceCriteria.joined(separator: "\n"))
            Text(template.expectedReturn)
        }
        .font(.caption).foregroundStyle(CockpitSignal.secondary).textSelection(.enabled)
    }

    private func apply(_ template: WorkRequestTemplate) {
        if boundaries.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            boundaries = template.writeBoundaries.joined(separator: "\n")
        }
        if criteria.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            criteria = template.acceptanceCriteria.joined(separator: "\n")
        }
        if expectedReturn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            expectedReturn = template.expectedReturn
        }
        notice = String(localized: "Vorlage ergänzt; vorhandene Texte und Quellen bleiben erhalten.", bundle: .main)
    }

    private func save() {
        let template = WorkRequestTemplate(
            name: savedName, writeBoundaries: boundaries.components(separatedBy: .newlines),
            acceptanceCriteria: criteria.components(separatedBy: .newlines), expectedReturn: expectedReturn,
        )
        Task {
            do {
                try await controller.save(template)
                selectedID = template.id
                savedName = ""
                notice = String(localized: "Auftragsvorlage gespeichert.", bundle: .main)
            } catch { notice = message(error) }
        }
    }

    private func message(_ error: any Error) -> String {
        switch error as? WorkRequestTemplateError {
        case .invalidTemplate:
            String(localized: "Name, Grenzen, Kriterien und erwartete Rückgabe vollständig ausfüllen.", bundle: .main)
        case .revisionConflict:
            String(
                localized: "Vorlagen inzwischen geändert. Öffne den Editor erneut; dein Auftrag bleibt erhalten.",
                bundle: .main,
            )
        case .storeFull:
            String(localized: "Die Vorlagensammlung ist voll.", bundle: .main)
        default:
            String(
                localized: "Vorlagen nicht verfügbar. Bestehende Vorlagen bleiben erhalten.",
                bundle: .main,
            )
        }
    }
}
