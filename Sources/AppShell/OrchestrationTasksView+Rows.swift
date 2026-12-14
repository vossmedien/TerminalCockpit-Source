import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

extension OrchestrationTasksView {
    func taskRow(_ task: OrchestrationTask) -> some View {
        let selected = !task.isArchived
            && (task.responsibleSession.map { controller.state.settings.selectedSessions.contains($0) } ?? false)
        return VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            sessionLink(task)
            taskHeader(task, selected: selected)
            taskStatus(task)
            if !task.isArchived, task.source.kind == .nativeGoal {
                Text(String(localized: "Neue Goals legst du in der Codex-Sitzung an.", bundle: .main))
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
            if let provider = task.snapshot.configuredProvider {
                Text("Codex-Anbieter: \(provider)").font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
            if let model = task.snapshot.model {
                Text("Codex-Modell: \(model) · \(task.snapshot.reasoningEffort ?? "Standard")")
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
            if !task.isArchived {
                OrchestrationSubagentsView(snapshot: task.snapshot)
            }
            OrchestrationWorkPackagesView(
                task: task, packages: controller.state.workPackages.filter { $0.parentTaskID == task.id },
                canEdit: selected, sessions: sessions, openSession: openSession,
                edit: { packageEditorRequest = .init(task: task, package: $0) },
                dispatch: dispatchWorkPackage,
                dispatchStatus: workPackageDispatchStatus,
            )
            if !task.isArchived {
                OrchestrationOrderTrees(task: task, packages: controller.state.workPackages)
            }
            if let step = task.snapshot.currentStep {
                Text(step).foregroundStyle(CockpitSignal.paper).textSelection(.enabled)
            }
            if let blocker = task.snapshot.blocker {
                Label(blocker.summary, systemImage: "pause.circle").foregroundStyle(CockpitSignal.secondary)
            }
            taskMetadata(task, selected: selected)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cockpitSignalCard(padding: CockpitSpacing.large)
    }

    @ViewBuilder
    func sessionLink(_ task: OrchestrationTask) -> some View {
        if let identity = task.responsibleSession,
           let session = sessions.first(where: { $0.id == identity.sessionID }) {
            Button { openSession(session.id) } label: {
                Label { Text(verbatim: "\(session.project) · \(session.session)") } icon: {
                    Image(systemName: "terminal")
                }
            }
            .buttonStyle(.link)
        }
    }

    /// Hints worth a look: an open blocker and a snapshot that needs re-syncing.
    func hintCount(_ task: OrchestrationTask) -> Int {
        guard !task.isArchived else { return 0 }
        return (task.snapshot.blocker == nil ? 0 : 1) + (task.snapshot.isFresh ? 0 : 1)
    }

    func taskHeader(_ task: OrchestrationTask, selected _: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: CockpitSpacing.medium) {
            if let identity = task.responsibleSession,
               let session = sessions.first(where: { $0.id == identity.sessionID }) {
                CockpitMonogram(project: session.project)
            }
            Text(task.source.goal
                .isEmpty ? String(localized: "Kein explizites Ziel bekannt", bundle: .main) : task.source.goal)
                .font(.cockpitSignal(.headline)).foregroundStyle(CockpitSignal.paper)
                .lineLimit(3).textSelection(.enabled)
            Spacer()
            let hints = hintCount(task)
            if hints > 0 {
                Text(hints == 1 ? String(localized: "1 Hinweis", bundle: .main)
                    : String(localized: "\(hints) Hinweise", bundle: .main))
                    .font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.onColor)
                    .padding(.horizontal, CockpitSpacing.small).padding(.vertical, 2)
                    .background(Capsule().fill(CockpitSignal.working))
            }
            if task.isArchived {
                Label(String(localized: "Archiviert", bundle: .main), systemImage: "archivebox")
                    .font(.caption).foregroundStyle(CockpitSignal.secondary)
            }
        }
    }

    func statusColor(_ status: OrchestrationTaskStatus) -> Color {
        switch status {
        case .working: CockpitSignal.working
        case .waiting: CockpitSignal.info
        case .decisionRequired: CockpitSignal.action
        case .completed: CockpitSignal.done
        case .unknown: CockpitSignal.trackOff
        }
    }

    func taskStatus(_ task: OrchestrationTask) -> some View {
        let status = controller.currentStatus(of: task, userTurnAt: task.latestUserTurn)
        return HStack(spacing: CockpitSpacing.small) {
            Circle().fill(statusColor(status)).frame(width: 8, height: 8).accessibilityHidden(true)
            Text(status.title).font(.callout).foregroundStyle(CockpitSignal.paper)
            Spacer()
            if !task.isArchived, task.source.kind == .explicitInstruction {
                Button(String(localized: "Neuer Auftrag", bundle: .main)) {
                    editorRequest = .init(task: task, mode: .newTask)
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
            }
            Button(task.isArchived
                ? String(localized: "Auftrag ansehen", bundle: .main)
                : String(localized: "Auftrag und Abnahme", bundle: .main)) {
                    editorRequest = .init(task: task, mode: task.isArchived ? .readOnly : .edit)
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle(selected: !task.isArchived))
        }
    }

    func taskMetadata(_ task: OrchestrationTask, selected: Bool) -> some View {
        HStack {
            Text(task.source.kind == .nativeGoal ? String(localized: "Natives Goal", bundle: .main) : String(
                localized: "Expliziter Auftrag",
                bundle: .main,
            ))
            if let archivedAt = task.archivedAt {
                let formatted = archivedAt.formatted(date: .abbreviated, time: .shortened)
                Text(String(localized: "Archiviert: \(formatted)", bundle: .main))
            } else {
                Text(task.snapshot.isFresh ? String(localized: "Aktuell", bundle: .main) : String(
                    localized: "Neuabgleich nötig",
                    bundle: .main,
                ))
            }
            Spacer()
            if !task.isArchived {
                modelToggle(task, selected: selected)
            }
        }
        .font(.caption).foregroundStyle(CockpitSignal.secondary)
    }

    func modelToggle(_ task: OrchestrationTask, selected: Bool) -> some View {
        Toggle(String(localized: "Modell automatisch wählen", bundle: .main), isOn: Binding(
            get: { task.modelStrategy.kind == .automatic },
            set: { enabled in
                var strategy = task.modelStrategy
                strategy.kind = enabled ? .automatic : .fixed
                Task { await controller.setModelStrategy(strategy, taskID: task.id) }
            },
        ))
        .toggleStyle(.switch).disabled(!selected)
    }
}
