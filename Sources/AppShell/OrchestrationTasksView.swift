import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

struct OrchestrationTasksView: View {
    let controller: OrchestrationController
    let sessions: [WorkspaceSession]
    let isRunning: (SessionID) -> Bool
    let connect: (WorkspaceSession) -> Void
    let openSession: (SessionID) -> Void
    let dispatchWorkPackage: (OrchestrationWorkPackageID, Int) async -> String
    let workPackageDispatchStatus: (OrchestrationWorkPackageID) -> WorkPackageDispatchStatus?
    @State var editorRequest: OrchestrationTaskEditorRequest?
    @State var packageEditorRequest: OrchestrationWorkPackageEditorRequest?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CockpitSpacing.large) {
                header
                if currentTasks.isEmpty {
                    ContentUnavailableView(
                        String(localized: "Keine aktuellen Aufträge", bundle: .main),
                        systemImage: "point.3.connected.trianglepath.dotted",
                    )
                }
                ForEach(currentTasks) { task in
                    taskRow(task)
                }
                if !archivedTasks.isEmpty {
                    sectionTitle(String(localized: "Archivierte Aufträge", bundle: .main))
                    ForEach(archivedTasks) { task in
                        taskRow(task)
                    }
                }
                sectionTitle(String(localized: "Sitzung verbinden", bundle: .main))
                Text(String(
                    localized: """
                    Eine lokal laufende Cockpit-CLI wird dafür regulär beendet und derselbe Thread sofort über die \
                    gemeinsame Laufzeit fortgesetzt. Fremde Writer werden nicht übernommen.
                    """,
                    bundle: .main,
                ))
                .font(.callout).foregroundStyle(CockpitSignal.secondary)
                ForEach(availableSessions) { session in
                    connectRow(session)
                }
            }.padding(CockpitSpacing.large)
        }
        .background(CockpitSignal.ink)
        .cockpitSheet(item: $editorRequest) { request in
            OrchestrationTaskEditor(task: request.task, controller: controller, mode: request.mode)
        }
        .cockpitSheet(item: $packageEditorRequest) { request in
            OrchestrationWorkPackageEditor(task: request.task, package: request.package, controller: controller)
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: CockpitSpacing.medium) {
            Text(String(localized: "Aktuelle Aufträge", bundle: .main))
                .font(.cockpitSignal(.title)).foregroundStyle(CockpitSignal.paper)
            Text(verbatim: "\(currentTasks.count)")
                .font(.cockpitSignal(.title3)).foregroundStyle(CockpitSignal.secondary)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.cockpitSignal(.title3)).foregroundStyle(CockpitSignal.paper)
            .padding(.top, CockpitSpacing.small)
    }

    private func connectRow(_ session: WorkspaceSession) -> some View {
        let selected = isSelected(session)
        return HStack(spacing: CockpitSpacing.medium) {
            CockpitMonogram(project: session.project)
            VStack(alignment: .leading) {
                Text(session.session).font(.cockpitSignal(.body)).foregroundStyle(CockpitSignal.paper)
                Text(verbatim: "\(session.project) · \(session.account)").font(.caption)
                    .foregroundStyle(CockpitSignal.secondary)
            }
            Spacer()
            Button(selected ? String(localized: "Erneut verbinden", bundle: .main)
                : String(localized: "Verbinden und auswählen", bundle: .main)) {
                    connect(session)
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
        }
        .cockpitSignalCard(padding: CockpitSpacing.medium)
    }

    private var currentTasks: [OrchestrationTask] {
        controller.state.tasks.filter { !$0.isArchived }
    }

    private var archivedTasks: [OrchestrationTask] {
        controller.state.tasks.filter(\.isArchived)
    }

    private var availableSessions: [WorkspaceSession] {
        sessions.filter { session in
            session.threadID != nil && session.threadID != controller.state.settings.orchestratorThreadID
                && (!isSelected(session) || controller.connectedIdentity(
                    sessionID: session.id, accountID: session.accountID,
                )?.threadID != session.threadID)
        }
    }

    private func isSelected(_ session: WorkspaceSession) -> Bool {
        controller.state.settings.selectedSessions.contains {
            $0.accountID == session.accountID && $0.threadID == session.threadID
        }
    }
}
