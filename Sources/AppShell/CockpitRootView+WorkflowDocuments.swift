import CoreDomain
import Foundation
import OrchestrationFeature

/// The contract document of workflow tasks (ADR 0048): read through the authorized reader and imported
/// by the controller. Entry points: the menu command "Workflow-Dokument einlesen …" and the dashboard's
/// "Neu einlesen" of a task that already names its document.
extension CockpitRootView {
    /// Nil when the document was imported, else the sentence to show.
    func readWorkflowDocument(at url: URL, expectedPath: String? = nil) async -> String? {
        guard let orchestration else {
            return String(localized: "Der Orchestrierungszustand ist noch nicht geladen.", bundle: .main)
        }
        guard let reader = workflowDocumentReader else {
            return String(localized: "Dokumentzugriff ist in diesem Kandidaten nicht eingerichtet.", bundle: .main)
        }
        do {
            let read = try await reader.read(at: url)
            let links = Dictionary(workspaceSessions.compactMap { session in
                orchestration.state.tasks.first {
                    !$0.isArchived && $0.responsibleSession?.sessionID == session.id
                        && $0.responsibleSession?.accountID == session.accountID
                        && $0.responsibleSession?.threadID == session.threadID
                }?.responsibleSession.map { (session.id, $0) }
            }) { first, _ in first }
            let saved = await orchestration.importWorkflowDocument(
                read, sessionLinks: links,
                allowedProjectPaths: Set(projectController.projects.map(\.canonicalPath)),
                expectedPath: expectedPath,
            )
            return saved ? nil : orchestration.notice ?? String(
                localized: "Das wurde nicht gespeichert.", bundle: .main,
            )
        } catch {
            return error.localizedDescription + " "
                + String(localized: "Letzter gültiger Stand bleibt erhalten.", bundle: .main)
        }
    }

    /// The file chosen in the menu command's panel.
    func importWorkflowDocument(_ result: Result<[URL], any Error>) {
        switch result {
        case let .success(urls):
            guard let url = urls.first else { return }
            Task { workflowImportNotice = await readWorkflowDocument(at: url) }
        case let .failure(error):
            workflowImportNotice = error.localizedDescription
        }
    }
}
