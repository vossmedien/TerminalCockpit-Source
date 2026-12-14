import AutomationDomain
import DesignSystem
import SwiftUI

public struct SchedulingView: View {
    @Bindable private var controller: SchedulingController
    @State private var selectedID: UUID?
    @State private var editor: ScheduleEditorPresentation?
    private let targets: [ScheduledTargetOption]
    private let preferredTarget: ScheduledTarget?
    private let accounts: [ScheduledAccountOption]

    public init(
        controller: SchedulingController, targets: [ScheduledTargetOption], preferredTarget: ScheduledTarget? = nil,
        accounts: [ScheduledAccountOption] = [],
    ) {
        self.controller = controller
        self.targets = targets
        self.preferredTarget = preferredTarget
        self.accounts = accounts
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: CockpitSpacing.medium) {
                Text("Geplante Aktionen", bundle: .main).font(.cockpitSignal(.title3))
                Spacer()
                Toggle(String(localized: "Archivierte", bundle: .main), isOn: $controller.showsArchived)
                    .toggleStyle(.checkbox)
                Button(String(localized: "Neue Aktion", bundle: .main)) { editor = .init(action: nil) }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                    .disabled(targets.isEmpty)
            }.padding(.horizontal, CockpitSpacing.large).padding(.top, CockpitSpacing.medium)
            Text("Ausführung bei geöffnetem Cockpit. Verpasste Termine folgen der gewählten Regel.", bundle: .main)
                .font(.caption).foregroundStyle(CockpitSignal.secondary).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, CockpitSpacing.large).padding(.bottom, CockpitSpacing.small)
            if let error = controller.error {
                Text(error).foregroundStyle(CockpitSignal.actionText).textSelection(.enabled)
                    .padding(.horizontal, CockpitSpacing.large)
            }
            if controller.actions.isEmpty {
                CockpitSignalEmptyState(
                    String(localized: "Keine geplanten Aktionen", bundle: .main), systemImage: "calendar.badge.clock",
                    message: String(
                        localized: "Eine geplante Aktion schickt einen Auftrag zur gewählten Zeit an eine Session.",
                        bundle: .main,
                    ),
                    actionTitle: targets.isEmpty ? nil : String(localized: "Neue Aktion", bundle: .main),
                    action: { editor = .init(action: nil) },
                )
            } else {
                content
            }
        }
        .frame(minWidth: 760, minHeight: 460)
        .task(id: controller.showsArchived) {
            do { try await controller.refresh() } catch { controller.error = error.localizedDescription }
        }
        .sheet(item: $editor) { presentation in
            ScheduledActionEditor(
                initial: presentation.action, targets: targets, preferredTarget: preferredTarget,
                accounts: accounts,
                externalError: controller.error,
                save: { action in
                    Task {
                        await controller.save(action, expectedRevision: presentation.action?.revision)
                        if controller.error == nil {
                            editor = nil
                        }
                    }
                }, cancel: { editor = nil },
            )
        }
    }
}

private extension SchedulingView {
    var content: some View {
        HSplitView {
            List(controller.actions, selection: $selectedID) { action in
                ScheduleRow(action: action).tag(action.id)
            }
            .scrollContentBackground(.hidden)
            .frame(minWidth: 260, idealWidth: 300, maxWidth: 340)
            if let action = controller.actions.first(where: { $0.id == selectedID }) {
                ScheduledActionDetail(
                    action: action, runs: controller.runs.filter { $0.scheduleID == action.id },
                    targetTitle: targets.first(where: { $0.target == action.target })?
                        .title ?? "Ziel nicht mehr verfügbar",
                    edit: { editor = .init(action: action) },
                    run: { requestID in Task { await controller.runNow(action, requestID: requestID) } },
                    changeStatus: { status in Task { await controller.setStatus(status, for: action) } },
                    skip: { Task { await controller.skipNext(action) } },
                )
                .frame(minWidth: 420, idealWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
            } else {
                CockpitSignalEmptyState(
                    String(localized: "Aktion auswählen", bundle: .main), systemImage: "calendar.badge.clock",
                )
                .frame(minWidth: 420, idealWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// One scheduled action: title, rule and next run; the status as a Signal badge in its role.
private struct ScheduleRow: View {
    let action: ScheduledAction

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(action.title).font(.headline).foregroundStyle(CockpitSignal.paper).lineLimit(2)
                Spacer()
                CockpitSignalBadge(action.status.title, role: action.status.signalRole).fixedSize()
            }
            Text(action.rule.title).font(.caption).foregroundStyle(CockpitSignal.secondary)
            Group {
                if let next = action.nextRunAt {
                    Text(next, format: .dateTime.day().month().hour().minute())
                } else {
                    Text("Kein weiterer Termin", bundle: .main)
                }
            }
            .font(.caption).foregroundStyle(CockpitSignal.secondary)
        }
        .padding(.vertical, 2)
    }
}

private struct ScheduleEditorPresentation: Identifiable {
    let id = UUID()
    let action: ScheduledAction?
}
