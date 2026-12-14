import AppKit
import CockpitInboxFeature
import DesignSystem
import Diagnostics
import SwiftUI
import UniformTypeIdentifiers

/// A small, local-only problem report: the user writes the text, reviews the redacted diagnostic
/// preview, and then copies a draft, saves the export, or opens a prefilled GitHub issue. Nothing is
/// uploaded automatically and the export is never attached without the user's save action.
struct ProblemReportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var controller: DiagnosticExportController
    @State private var title = ""
    @State private var details = ""
    @State private var includesDiagnostics = true
    @State private var notice: String?

    init(exporter: (any DiagnosticExportProviding)?) {
        _controller = State(initialValue: DiagnosticExportController(exporter: exporter))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.large) {
            VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
                Text(String(localized: "Problem melden", bundle: .main))
                    .font(.cockpitSignal(.title2))
                Text(
                    String(
                        localized: """
                        Die App lädt nichts hoch. Du prüfst den redigierten Export, kopierst einen Entwurf \
                        oder öffnest ein GitHub-Issue und hängst die Datei dort bewusst an.
                        """,
                        bundle: .main,
                    ),
                )
                .font(.callout)
                .foregroundStyle(CockpitSignal.secondary)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: CockpitSpacing.large) {
                    TextField(String(localized: "Kurzbeschreibung", bundle: .main), text: $title)
                        .textFieldStyle(.plain).padding(.horizontal, CockpitSpacing.small).frame(minHeight: 32)
                        .cockpitSignalTextField()
                        .accessibilityLabel(String(localized: "Kurzbeschreibung des Problems", bundle: .main))

                    TextEditor(text: $details)
                        .font(.body)
                        .frame(minHeight: 130)
                        .cockpitSignalTextField()
                        .overlay(alignment: .topLeading) {
                            if details.isEmpty {
                                Text(String(
                                    localized: "Was ist passiert? Was hast du erwartet?",
                                    bundle: .main,
                                ))
                                .foregroundStyle(CockpitSignal.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 14)
                                .allowsHitTesting(false)
                            }
                        }
                        .accessibilityLabel(String(localized: "Beschreibung des Problems", bundle: .main))

                    Toggle(
                        String(localized: "Redigierte Diagnose in den Entwurf aufnehmen", bundle: .main),
                        isOn: $includesDiagnostics,
                    )
                    if includesDiagnostics {
                        diagnostics
                    }
                    if let notice {
                        Label(notice, systemImage: "checkmark.circle")
                            .font(.caption)
                            .foregroundStyle(CockpitSignal.secondary)
                            .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)

            HStack {
                Spacer()
                Button(String(localized: "Abbrechen", bundle: .main)) { dismiss() }
                    .keyboardShortcut(.cancelAction).buttonStyle(CockpitSignalCapsuleButtonStyle())
                Button(String(localized: "Entwurf kopieren", bundle: .main)) { copyDraft() }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle()).disabled(!canSubmit)
                Button(String(localized: "GitHub-Issue öffnen", bundle: .main)) { openIssue() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(CockpitSignalActionButtonStyle())
                    .disabled(!canSubmit)
            }
        }
        .padding(CockpitSpacing.xxLarge)
        .cockpitResizableSheet(minWidth: 500, idealWidth: 720, minHeight: 420, idealHeight: 580)
        .task { await controller.prepare() }
    }

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.small) {
            Text(String(localized: "Lokale Diagnose", bundle: .main))
                .font(.headline)
            Text(
                String(
                    localized: "Secrets, Konten und Identitäten werden vor dem Export redigiert.",
                    bundle: .main,
                ),
            )
            .font(.caption)
            .foregroundStyle(CockpitSignal.secondary)
            switch controller.status {
            case .preparing:
                ProgressView(String(localized: "Prüfe lokalen Export …", bundle: .main))
            case let .failed(message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(CockpitSignal.secondary)
            case let .exported(filename):
                Label(
                    String(localized: "\(filename) wurde lokal gesichert.", bundle: .main),
                    systemImage: "checkmark.circle",
                )
                .font(.caption)
                .foregroundStyle(CockpitSignal.secondary)
            case .idle, .ready, .exporting:
                EmptyView()
            }
            if let preview = controller.preview {
                previewView(preview)
                Button(String(localized: "Redigierten Export sichern …", bundle: .main)) {
                    chooseDestination()
                }
                .buttonStyle(CockpitSignalCapsuleButtonStyle()).disabled(controller.status == .exporting)
            }
        }
        .padding(CockpitSpacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cockpitSignalSurface(radius: CockpitSignal.rowRadius)
    }

    private func previewView(_ preview: DiagnosticExportPreview) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(
                String(localized: "Ereignisse", bundle: .main),
                value: preview.eventCount.formatted(),
            )
            LabeledContent(
                String(localized: "Exportgröße", bundle: .main),
                value: ByteCountFormatter.string(fromByteCount: Int64(preview.encodedBytes), countStyle: .file),
            )
            LabeledContent(
                String(localized: "Kategorien", bundle: .main),
                value: preview.categories.isEmpty
                    ? String(localized: "Keine", bundle: .main)
                    : preview.categories.joined(separator: ", "),
            )
        }
        .font(.caption)
        .accessibilityElement(children: .contain)
    }

    private var canSubmit: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var draft: ProblemReportDraft {
        ProblemReportDraft(
            title: title,
            details: details,
            preview: includesDiagnostics ? controller.preview : nil,
        )
    }

    private var safeTitle: String {
        draft.safeTitle
    }

    private func copyDraft() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(draft.text, forType: .string)
        notice = String(localized: "Entwurf kopiert. Die Diagnose bleibt lokal.", bundle: .main)
    }

    private func openIssue() {
        var components = URLComponents(string: "https://github.com/vossmedien/TerminalCockpit/issues/new")
        components?.queryItems = [
            URLQueryItem(name: "title", value: safeTitle),
            URLQueryItem(name: "body", value: String(draft.text.prefix(6000))),
        ]
        guard let url = components?.url else {
            notice = String(localized: "Der Issue-Entwurf konnte nicht geöffnet werden.", bundle: .main)
            return
        }
        NSWorkspace.shared.open(url)
        notice = String(
            localized: "Issue-Entwurf im Browser geöffnet. Bitte vor dem Absenden prüfen.",
            bundle: .main,
        )
    }

    private func chooseDestination() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "terminal-cockpit-diagnostics.json"
        panel.prompt = String(localized: "Sichern", bundle: .main)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await controller.write(to: url) }
    }
}
