import DesignSystem
import SwiftUI

extension RuntimeSwitchSheet {
    func beginPreview(_ selection: RuntimeSwitchOptions) {
        guard models.contains(where: { $0.id == model }) else { return }
        previewTask?.cancel()
        previewOptions = selection
        previewError = nil
        isPreparingPreview = true
        previewStartedAt = Date()
        let selectedTarget = target
        previewTask = Task {
            do {
                let captured = try await loadPreview(request, selectedTarget, selection)
                guard !Task.isCancelled else { return }
                guard captured.target == selectedTarget, target == selectedTarget else {
                    throw RuntimeSwitchPreviewError.sourceChanged
                }
                preview = captured
            } catch {
                guard !Task.isCancelled else { return }
                previewError = error.localizedDescription
            }
            isPreparingPreview = false
            previewStartedAt = nil
        }
    }

    var previewFooter: some View {
        HStack(spacing: CockpitSpacing.small) {
            Button {
                previewTask?.cancel()
                isPreparingPreview = false
                preview = nil
                previewError = nil
            } label: {
                Image(systemName: "arrow.uturn.backward")
            }
            .buttonStyle(CockpitIconButtonStyle())
            .accessibilityLabel(String(localized: "Zur Zielauswahl", bundle: .main))
            .help(String(localized: "Zur Zielauswahl", bundle: .main))
            Spacer()
            Button(String(localized: "Abbrechen", bundle: .main)) {
                previewTask?.cancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            Button(String(localized: "Bestätigen und starten", bundle: .main)) {
                guard let preview, preview.target == target,
                      models.contains(where: { $0.id == target.model }) else { return }
                var confirmed = previewOptions
                confirmed.preparedPreview = preview
                submit(preview.target, confirmed)
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(CockpitSignalActionButtonStyle())
            .disabled(preview == nil || isPreparingPreview)
            .accessibilityIdentifier("handoff.preview.confirm")
        }
    }

    /// Restarts the preview without waiting for the source turn. The policy carries into the switch,
    /// so the running turn is interrupted exactly as the button says.
    func resumeWithoutWaiting() {
        var selection = previewOptions
        selection.policy = .interruptActiveTurn
        previewOptions = selection
        preview = nil
        beginPreview(selection)
    }
}
