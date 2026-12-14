import AppKit
import CockpitInboxFeature
import DesignSystem
import Diagnostics
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticExportSection: View {
    @State private var controller: DiagnosticExportController

    init(exporter: (any DiagnosticExportProviding)?) {
        _controller = State(initialValue: DiagnosticExportController(exporter: exporter))
    }

    var body: some View {
        Section("Datenschutz & Diagnose") {
            Label(String(localized: "Keine automatische Telemetrie", bundle: .main), systemImage: "hand.raised")
            Text(
                String(
                    localized: "Diagnosen bleiben lokal. Vor dem Sichern zeigt die App nur Umfang und Kategorien; ",
                    bundle: .main,
                )
                    + String(
                        localized: "Secrets und Identitäten werden vor Speicherung und Export redigiert.",
                        bundle: .main,
                    ),
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            Button(String(localized: "Export prüfen …", bundle: .main)) {
                Task { await controller.prepare() }
            }
            .disabled(!controller.isAvailable || controller.status == .preparing)
            if let preview = controller.preview {
                DiagnosticExportPreviewView(preview: preview)
                Button("Redigierten Export sichern …", action: chooseDestination)
                    .disabled(controller.status == .exporting)
            }
            statusView
        }
    }

    @ViewBuilder
    private var statusView: some View {
        switch controller.status {
        case .preparing, .exporting:
            ProgressView(controller
                .status == .preparing ? String(localized: "Prüfe lokalen Export …", bundle: .main) : "Sichere Export …")
        case let .exported(filename):
            Label("\(filename) wurde lokal gesichert.", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        case let .failed(message):
            Label(message, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
        case .idle, .ready:
            EmptyView()
        }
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

private struct DiagnosticExportPreviewView: View {
    let preview: DiagnosticExportPreview

    var body: some View {
        Group {
            LabeledContent(String(localized: "Ereignisse", bundle: .main), value: preview.eventCount.formatted())
            LabeledContent(String(localized: "Exportgröße", bundle: .main), value: ByteCountFormatter.string(
                fromByteCount: Int64(preview.encodedBytes),
                countStyle: .file,
            ))
            LabeledContent(
                "Kategorien",
                value: preview.categories.isEmpty
                    ? String(localized: "Keine", bundle: .main)
                    : preview.categories.joined(separator: ", "),
            )
        }
        .accessibilityElement(children: .contain)
    }
}
