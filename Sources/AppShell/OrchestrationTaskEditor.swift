import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import OrchestrationFeature
import SwiftUI

enum OrchestrationTaskEditorMode: Equatable {
    case edit
    case newTask
    case readOnly
}

struct OrchestrationTaskEditorRequest: Identifiable {
    let id = UUID()
    let task: OrchestrationTask
    let mode: OrchestrationTaskEditorMode
}

struct OrchestrationTaskEditor: View {
    @Environment(\.dismiss) private var dismiss
    let task: OrchestrationTask
    let controller: OrchestrationController
    let mode: OrchestrationTaskEditorMode
    @State private var instruction = ""
    @State private var criteria = ""
    @State private var saveError: String?
    @State private var isSaving = false
    @State private var dependencies = Set<OrchestrationTaskID>()
    @State private var risk: WorkflowRiskClass?
    @State private var securityRelevant = false
    @State private var visibleChange = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.cockpitSignal(.headline))
            if mode == .readOnly || task.source.kind == .nativeGoal {
                Text(task.source.goal).textSelection(.enabled)
                sourceExplanation
            } else {
                TextEditor(text: $instruction).frame(minHeight: 100).cockpitSignalTextField()
                    .accessibilityLabel(String(localized: "Expliziter Auftrag", bundle: .main))
            }
            Text(String(localized: "Abnahmekriterien (ein Kriterium pro Zeile)", bundle: .main))
            if mode == .readOnly {
                readOnlyCriteria
            } else {
                TextEditor(text: $criteria).frame(minHeight: 100).cockpitSignalTextField()
                    .accessibilityLabel(String(localized: "Abnahmekriterien", bundle: .main))
            }
            if mode == .edit {
                dependencySelection
            }
            qualitySelection
            if let saveError {
                Text(saveError).foregroundStyle(.red).font(.caption)
            }
            HStack {
                Spacer()
                Button(mode == .readOnly
                    ? String(localized: "Schließen", bundle: .main)
                    : String(localized: "Abbrechen", bundle: .main)) { dismiss() }
                if mode != .readOnly {
                    Button(String(localized: "Übernehmen", bundle: .main)) { save() }
                }
            }.disabled(isSaving)
        }
        .padding(24).frame(width: 560)
        .task {
            if mode != .newTask {
                instruction = task.source.goal
                criteria = task.snapshot.completionCriteria.joined(separator: "\n")
                dependencies = Set(task.snapshot.dependencies)
                risk = task.workflow?.risk
                securityRelevant = task.workflow?.isSecurityRelevant ?? false
                visibleChange = task.workflow?.isVisibleChange ?? false
            } else {
                risk = .productive
            }
        }
    }

    private var title: String {
        switch mode {
        case .edit: String(localized: "Auftrag und Abnahme", bundle: .main)
        case .newTask: String(localized: "Neuer Auftrag", bundle: .main)
        case .readOnly: String(localized: "Archivierter Auftrag", bundle: .main)
        }
    }

    @ViewBuilder
    private var sourceExplanation: some View {
        if mode == .readOnly {
            Text(task.source.kind == .nativeGoal
                ? String(localized: "Quelle: natives Goal in Codex", bundle: .main)
                : String(localized: "Quelle: expliziter Auftrag", bundle: .main))
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text(String(localized: "Das native Goal wird in der Codex-Sitzung gepflegt.", bundle: .main))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var readOnlyCriteria: some View {
        if task.snapshot.completionCriteria.isEmpty {
            Text(String(localized: "Keine eigenen Abnahmekriterien", bundle: .main))
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(task.snapshot.completionCriteria.enumerated()), id: \.offset) { index, criterion in
                    Text("\(index + 1). \(criterion)").textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder private var qualitySelection: some View {
        if mode != .readOnly {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "Risikoklasse", bundle: .main)).font(.headline)
                Picker(String(localized: "Risikoklasse", bundle: .main), selection: $risk) {
                    Text(String(localized: "Nicht klassifiziert", bundle: .main))
                        .tag(WorkflowRiskClass?.none)
                    ForEach(WorkflowRiskClass.allCases, id: \.self) { value in
                        Text(value.title).tag(Optional(value))
                    }
                }.pickerStyle(.segmented)
                Text(risk?.guidance ?? String(
                    localized: "Ohne Klasse gelten die bisherigen Regeln; das Gate bleibt unscharf.",
                    bundle: .main,
                ))
                .font(.caption).foregroundStyle(.secondary)
                Toggle(String(localized: "Sicherheitsrelevant", bundle: .main), isOn: $securityRelevant)
                Toggle(String(localized: "Sichtbare Änderung", bundle: .main), isOn: $visibleChange)
            }
        }
    }

    private func save() {
        isSaving = true
        Task {
            let values = criteria.components(separatedBy: "\n")
            let quality = WorkflowQualitySelection(
                risk: risk, securityRelevant: securityRelevant, visibleChange: visibleChange,
            )
            let saved = if mode == .newTask {
                await controller.startNewTask(
                    replacing: task.id, instruction: instruction, criteria: values, quality: quality,
                )
            } else {
                await controller.updateTask(
                    task.id,
                    instruction: instruction,
                    criteria: values,
                    dependencies: Array(dependencies),
                    quality: quality,
                )
            }
            isSaving = false
            if saved {
                dismiss()
            } else {
                saveError = controller.notice
            }
        }
    }

    private var dependencySelection: some View {
        DisclosureGroup(String(localized: "Abhängigkeiten", bundle: .main)) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Wähle Aufgaben, deren Ergebnis oder Entscheidung dieser Auftrag benötigt.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(controller.state.tasks.filter { $0.id != task.id }) { other in
                        Toggle(isOn: Binding(
                            get: { dependencies.contains(other.id) },
                            set: { enabled in
                                if enabled {
                                    dependencies.insert(other.id)
                                } else {
                                    dependencies.remove(other.id)
                                }
                            },
                        )) {
                            Text(other.source.goal.isEmpty ? "Aufgabe ohne Ziel" : other.source.goal)
                                .lineLimit(2)
                        }
                        .disabled(dependencies.count >= 12 && !dependencies.contains(other.id))
                    }
                }
            }.frame(maxHeight: 150)
        }
    }
}
