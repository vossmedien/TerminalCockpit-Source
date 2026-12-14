import CockpitInboxFeature
import CoreDomain
import Observation
import PersistenceAPI
import ProjectFeature
import ReleaseChannelFeature
import SwiftUI

extension EnvironmentValues {
    @Entry var presentationRoot = PresentationRootResolver(resolve: { _ in nil })
}

struct PresentationRootResolver {
    let resolve: (WorkResultSource) -> URL?
}

/// Composition only: trusted inventory and retained worktree registrations supply the scope.
enum PresentationReaderScope {
    static func root(
        for source: WorkResultSource, projects: [PersistedProject], sessions: [WorkspaceSession],
        worktrees: [String: String],
    ) -> URL? {
        let target = source.target
        guard let project = projects.first(where: { $0.id == target.projectID && $0.kind == .project }),
              let session = sessions.first(where: {
                  $0.id == target.sessionID && $0.projectID == target.projectID
                      && $0.accountID == target.accountID && $0.threadID == source.threadID
              }) else { return nil }
        let path = URL(fileURLWithPath: session.path).standardizedFileURL.path
        let registered = worktrees.keys.filter { contains(path, root: $0) }.max { $0.count < $1.count }
        if let registered, worktrees[registered] != project.id.rawValue.uuidString {
            return nil
        }
        let root = registered.map {
            contains(project.canonicalPath, root: $0) ? project.canonicalPath : $0
        } ?? project.canonicalPath
        guard contains(path, root: root) else { return nil }
        return URL(fileURLWithPath: root, isDirectory: true)
    }

    private static func contains(_ path: String, root: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }
}

extension CockpitRootView {
    var presentationDocumentRoot: PresentationRootResolver {
        PresentationRootResolver { source in
            PresentationReaderScope.root(
                for: source, projects: projectController.listedProjects, sessions: workspaceSessions,
                worktrees: UserDefaults.cockpit.dictionary(forKey: CockpitWorktrees.key) as? [String: String] ?? [:],
            )
        }
    }
}

@MainActor @Observable
final class PresentationReaderModel {
    private(set) var document: PresentationDocument?
    private(set) var failure: String?
    private(set) var isLoading = false
    let reference: String
    private let root: URL?
    private let reader: any PresentationDocumentReading

    init(reference: String, root: URL?, reader: any PresentationDocumentReading = PresentationReader()) {
        self.reference = reference
        self.root = root
        self.reader = reader
    }

    func load(window: Int = 0) async {
        guard !isLoading else { return }
        guard let root else {
            failure = "Projekt- oder Worktree-Zuordnung nicht verfügbar."
            document = nil
            return
        }
        isLoading = true
        failure = nil
        defer { isLoading = false }
        do {
            document = try await reader.read(.init(
                reference: reference, root: root, windowIndex: window, expectedRevision: document?.revision,
            ))
        } catch {
            document = nil
            failure = Self.message(error)
        }
    }

    private static func message(_ error: Error) -> String {
        switch error as? PresentationReadError {
        case .outsideScope: "Dokument liegt außerhalb des Projekt- oder Worktree-Roots."
        case .forbiddenPath: "Geschützter Pfad oder symbolischer Link: Lesen abgelehnt."
        case .notMarkdown: "Nur Markdown-Dokumente (.md oder .markdown) sind lesbar."
        case .notRegularFile: "Das Dokument ist keine reguläre, eindeutig verknüpfte Datei."
        case .missing: "Die Datei wurde nicht gefunden."
        case .invalidUTF8: "Das Dokument enthält kein gültiges UTF-8."
        case .invalidWindow: "Dieses Dokumentfenster ist nicht verfügbar. Bitte neu laden."
        case .changedDuringRead: "Datei während des Lesens geändert. Bitte bei Fenster 1 neu laden."
        default: "Das Dokument konnte nicht gelesen werden."
        }
    }
}

struct PresentationReaderView: View {
    @State var model: PresentationReaderModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Dokument lesen", systemImage: "doc.text").font(.title2)
            Text(model.reference).font(.caption).textSelection(.enabled).lineLimit(3)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            controls
        }
        .padding(20).frame(minWidth: 520, idealWidth: 720, minHeight: 400, idealHeight: 600)
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .accessibilityIdentifier("presentation.reader")
        .task {
            // A caller that already loaded a window (for example a peek) is not reset to window 1.
            if model.document == nil {
                await model.load()
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.isLoading {
                ProgressView("Dokument wird gelesen …")
            }
            if let failure = model.failure {
                Label(failure, systemImage: "exclamationmark.triangle").textSelection(.enabled)
            }
            if let document = model.document {
                if document.revisionConflict {
                    Label("Datei geändert. Neustart bei Fenster 1.", systemImage: "arrow.counterclockwise")
                        .foregroundStyle(.orange).accessibilityIdentifier("presentation.revisionConflict")
                }
                if document.isTruncated {
                    Text("Auf 64 KiB gekürzt. Der Rest der Datei wird nicht gelesen.")
                        .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("presentation.truncated")
                }
                ScrollView {
                    CockpitMarkdownView(document.markdown)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(4)
                }.id(document.revision + ":\(document.windowIndex)")
            }
        }
    }

    private var controls: some View {
        HStack {
            Button("Neu laden") { Task { await model.load() } }
                .disabled(model.isLoading)
            if let document = model.document {
                Button("Zurück") { Task { await model.load(window: document.windowIndex - 1) } }
                    .disabled(document.windowIndex == 0 || model.isLoading)
                Text("Fenster \(document.windowIndex + 1)").font(.caption).monospacedDigit()
                Button("Weiter") { Task { await model.load(window: document.windowIndex + 1) } }
                    .disabled(!document.hasNextWindow || model.isLoading)
                    .accessibilityIdentifier("presentation.nextWindow")
            }
            Spacer()
            Button("Schließen") { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }
}
