import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import PersistenceAPI
import ProjectFeature
import ReleaseChannelFeature
import SwiftUI

struct SessionProjectMoveActions {
    let present: (WorkspaceSession) -> Void
}

extension EnvironmentValues {
    @Entry var sessionProjectMoveActions: SessionProjectMoveActions?
}

struct SessionProjectMovePresentation: ViewModifier {
    let projects: [PersistedProject]
    let binding: (WorkspaceSession) throws -> SessionProjectMoveBinding
    let submit: (SessionProjectMoveRequest) async throws -> SessionProjectMoveReceipt
    @State private var selectedSession: WorkspaceSession?

    func body(content: Content) -> some View {
        content
            .environment(\.sessionProjectMoveActions, .init(present: { selectedSession = $0 }))
            .cockpitSheet(item: $selectedSession) { session in
                SessionProjectMoveSheet(
                    session: session, projects: projects.filter { $0.id != session.projectID && $0.kind == .project },
                    source: { try binding(session) }, submit: submit,
                )
            }
    }
}

private struct SessionProjectMoveSheet: View {
    let session: WorkspaceSession
    let projects: [PersistedProject]
    let source: () throws -> SessionProjectMoveBinding
    let submit: (SessionProjectMoveRequest) async throws -> SessionProjectMoveReceipt
    @Environment(\.dismiss) private var dismiss
    @State private var selectedProjectID: ProjectID?
    @State private var directory = ""
    @State private var isMoving = false
    @State private var outcome: SessionProjectMoveReceipt?
    @State private var failure: String?

    private var project: PersistedProject? {
        projects.first { $0.id == selectedProjectID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            Label("Projekt wechseln", systemImage: "arrow.left.arrow.right").font(.cockpitSignal(.title2))
            Text(session.session).foregroundStyle(CockpitSignal.secondary).lineLimit(2)
            VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
                LabeledContent("Aktuelles Projekt", value: session.project)
                Text(session.path).font(.caption).foregroundStyle(CockpitSignal.secondary).textSelection(.enabled)
            }
            .padding(CockpitSpacing.medium).frame(maxWidth: .infinity, alignment: .leading)
            .cockpitSignalSurface(radius: CockpitRadius.panel)
            Picker("Zielprojekt", selection: $selectedProjectID) {
                Text("Projekt auswählen").tag(ProjectID?.none)
                ForEach(projects) { project in Text(project.name).tag(Optional(project.id)) }
            }
            .disabled(isMoving || outcome != nil)
            TextField("Arbeitsordner", text: $directory)
                .textFieldStyle(.roundedBorder)
                .disabled(project == nil || isMoving || outcome != nil)
            Text("Verlauf und Goal bleiben erhalten. Beende zuerst den Sessionprozess und kläre offene Eingaben.")
                .font(.callout).foregroundStyle(CockpitSignal.secondary)
            if let failure {
                Text(failure).foregroundStyle(CockpitSignal.actionText).textSelection(.enabled)
            }
            if let outcome {
                Text(resultText(outcome)).textSelection(.enabled).font(.callout)
            }
            HStack(spacing: CockpitSpacing.small) {
                if isMoving {
                    ProgressView()
                }
                Spacer()
                Button(outcome == nil ? "Abbrechen" : "Schließen") { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(isMoving)
                    .buttonStyle(CockpitSignalCapsuleButtonStyle())
                Button("Projekt wechseln") { move() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(CockpitSignalActionButtonStyle())
                    .disabled(project == nil || directory.isEmpty || isMoving || outcome != nil)
            }
        }
        .padding(20)
        .frame(width: 560)
        .interactiveDismissDisabled(isMoving)
        .onChange(of: selectedProjectID) { _, _ in directory = project?.canonicalPath ?? "" }
    }

    private func move() {
        guard let project else { return }
        isMoving = true; failure = nil
        Task { @MainActor in
            defer { isMoving = false }
            do {
                outcome = try await submit(.init(
                    id: UUID(), source: source(), destination: .init(
                        projectID: project.id, projectPath: project.canonicalPath, workingDirectory: directory,
                    ),
                ))
            } catch { failure = error.localizedDescription }
        }
    }

    private func resultText(_ receipt: SessionProjectMoveReceipt) -> String {
        let message: String = switch receipt.phase {
        case .moved: "Projekt gewechselt. Du kannst dieselbe Session im Zielprojekt fortsetzen."
        case .queued, .moving: "Projektwechsel läuft. Diese Anfrage wird nur einmal ausgeführt."
        case .refused: receipt.detail?.hasPrefix("MOVE_ROLLED_BACK:") == true
            ? "Projektwechsel zurückgenommen. Ursprünglicher Arbeitsordner und Goal wurden bestätigt."
            : "Projektwechsel abgewiesen. Der Wechsel wurde nicht begonnen."
        case .unknown: "Ergebnis ungeklärt. Prüfe diese Quittung vor einem weiteren Versuch."
        }
        let cause = receipt.detail.flatMap(SessionProjectMoveError.init(rawValue:))?.localizedDescription
            ?? receipt.detail
        return [message, cause, "Quittung: " + receipt.request.id].compactMap(\.self).joined(separator: "\n")
    }
}
