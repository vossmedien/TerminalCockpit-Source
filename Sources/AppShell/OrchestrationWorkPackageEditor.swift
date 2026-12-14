import CockpitInboxFeature
import CoreDomain
import OrchestrationFeature
import ReleaseChannelFeature
import SwiftUI

struct OrchestrationWorkPackageEditorRequest: Identifiable {
    let id = UUID()
    let task: OrchestrationTask
    let package: OrchestrationWorkPackage?
}

struct OrchestrationWorkPackageEditor: View {
    @Environment(\.dismiss) private var dismiss
    let task: OrchestrationTask
    let package: OrchestrationWorkPackage?
    let controller: OrchestrationController
    @State private var title = ""
    @State private var sources = ""
    @State private var boundaries = ""
    @State private var selectedDependencies = Set<OrchestrationWorkPackageID>()
    @State private var criteria = ""
    @State private var expectedReturn = ""
    @State private var status: OrchestrationWorkPackageStatus = .planned
    @State private var statusReason = ""
    @State private var newEvidence = ""
    @State private var childThreadID = ""
    @State private var isSaving = false
    @State private var saveError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(package == nil
                    ? String(localized: "Arbeitspaket anlegen", bundle: .main)
                    : String(localized: "Arbeitspaket bearbeiten", bundle: .main))
                    .font(.headline)
                TextField(String(localized: "Titel", bundle: .main), text: $title)
                multiline(String(localized: "Quellen (eine pro Zeile)", bundle: .main), text: $sources)
                WorkRequestTemplatePicker(
                    boundaries: $boundaries, criteria: $criteria, expectedReturn: $expectedReturn,
                )
                multiline(
                    String(localized: "Schreib- und Zugriffsgrenzen (eine pro Zeile)", bundle: .main),
                    text: $boundaries,
                )
                multiline(
                    String(localized: "Abnahmekriterien (ein Kriterium pro Zeile)", bundle: .main),
                    text: $criteria,
                )
                multiline(String(localized: "Erwartete Rückgabe", bundle: .main), text: $expectedReturn)
                dependencyPicker
                Picker(String(localized: "Fachlicher Status", bundle: .main), selection: $status) {
                    ForEach(OrchestrationWorkPackageStatus.allCases, id: \.self) { value in
                        Text(value.title).tag(value)
                    }
                }
                TextField(String(localized: "Statusbegründung", bundle: .main), text: $statusReason)
                multiline(
                    String(localized: "Neue Ergebnisbelege (einer pro Zeile)", bundle: .main),
                    text: $newEvidence,
                )
                childPicker
                if let saveError {
                    Text(saveError).font(.caption).foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button(String(localized: "Abbrechen", bundle: .main)) { dismiss() }
                    Button(String(localized: "Übernehmen", bundle: .main)) { save() }
                        .disabled(isSaving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(24)
        }
        .frame(width: 600, height: 660)
        .task { load() }
    }

    private func multiline(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption)
            TextEditor(text: text).frame(minHeight: 58).border(.quaternary)
                .accessibilityLabel(label)
        }
    }

    @ViewBuilder
    private var dependencyPicker: some View {
        let candidates = controller.state.workPackages.filter {
            $0.parentTaskID == task.id && $0.id != package?.id
        }
        if !candidates.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Abhängigkeiten", bundle: .main)).font(.caption.weight(.semibold))
                ForEach(candidates) { candidate in
                    Toggle(candidate.title, isOn: Binding(
                        get: { selectedDependencies.contains(candidate.id) },
                        set: { selected in
                            if selected {
                                selectedDependencies.insert(candidate.id)
                            } else {
                                selectedDependencies.remove(candidate.id)
                            }
                        },
                    ))
                }
            }
        }
    }

    @ViewBuilder
    private var childPicker: some View {
        let available = task.snapshot.isFresh ? (task.snapshot.subagents?.items ?? []) : []
        if !available.isEmpty || !childThreadID.isEmpty {
            Picker(String(localized: "Nativer Subagent", bundle: .main), selection: $childThreadID) {
                Text(String(localized: "Keiner", bundle: .main)).tag("")
                ForEach(available, id: \.threadID) { child in
                    Text(child.preview ?? child.threadID).tag(child.threadID)
                }
                if !childThreadID.isEmpty, !available.contains(where: { $0.threadID == childThreadID }) {
                    Text(String(localized: "Bisherige Zuordnung – Neuabgleich nötig", bundle: .main))
                        .tag(childThreadID)
                }
            }
            Text(String(
                localized: "Nur geprüfte Direktkinder dieser Projektsitzung können neu verknüpft werden.",
                bundle: .main,
            ))
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func load() {
        guard let package else { return }
        title = package.title
        sources = package.sourceReferences.joined(separator: "\n")
        boundaries = package.writeBoundaries.joined(separator: "\n")
        selectedDependencies = Set(package.dependencies)
        criteria = package.acceptanceCriteria.joined(separator: "\n")
        expectedReturn = package.expectedReturn
        status = package.status
        statusReason = package.statusReason ?? ""
        childThreadID = package.activeExecutionThreadID ?? ""
    }

    private func lines(_ value: String) -> [String] {
        value.components(separatedBy: .newlines)
    }

    private func save() {
        isSaving = true
        let draft = OrchestrationWorkPackageDraft(
            title: title, sourceReferences: lines(sources), writeBoundaries: lines(boundaries),
            dependencies: selectedDependencies.sorted { $0.rawValue.uuidString < $1.rawValue.uuidString },
            acceptanceCriteria: lines(criteria), expectedReturn: expectedReturn,
            status: status, statusReason: statusReason, newEvidenceReferences: lines(newEvidence),
            activeChildThreadID: childThreadID.isEmpty ? nil : childThreadID,
        )
        Task {
            let saved = await controller.saveWorkPackage(
                draft, parentTaskID: task.id, replacing: package?.id, expectedRevision: package?.revision,
            )
            isSaving = false
            if saved {
                dismiss()
            } else {
                saveError = controller.notice ?? String(
                    localized: "Arbeitspaket konnte nicht gespeichert werden.",
                    bundle: .main,
                )
            }
        }
    }
}
