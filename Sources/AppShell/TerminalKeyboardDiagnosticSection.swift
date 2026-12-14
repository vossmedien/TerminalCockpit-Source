import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// This section exists only in the owned E2E fixture's session menu.
struct TerminalKeyboardDiagnosticSection: View {
    let controller: TerminalKeyboardDiagnosticController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "Eingabediagnose der Testsession", bundle: .main)).font(.caption.weight(.semibold))
            Text(String(localized: "Nur Fokus und Modi · 3 Minuten · maximal 128 Einträge", bundle: .main))
                .font(.caption2).foregroundStyle(.secondary)
            Button(String(localized: "Metadataprobe starten", bundle: .main)) { controller.arm() }
                .disabled(controller.isWriting)
            Button(String(localized: "Probe stoppen und sichern …", bundle: .main), action: save)
                .disabled(!controller.isArmed || controller.isWriting)
            if let error = controller.exportError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .accessibilityIdentifier("terminal.fixtureKeyboardDiagnostics")
    }

    private func save() {
        controller.stop()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "terminal-keyboard-metadata-\(UUID().uuidString).json"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        Task { await controller.write(to: destination) }
    }
}
