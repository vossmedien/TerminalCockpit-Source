import CockpitInboxFeature
import ReleaseChannelFeature
import SwiftUI

extension EnvironmentValues {
    /// The app's single dictation for composers that fill a draft of their own (lead chat, session
    /// chat, answer fields); set by the window that owns the microphone.
    @Entry var composerDictation: ComposerDictation?
}

/// Starts the app's one dictation for a composer's own draft.
@MainActor
struct ComposerDictation {
    let controller: VoiceInputController
    let start: @MainActor (UUID) -> Void

    func lane(for id: UUID) -> ComposerDictationLane {
        ComposerDictationLane(controller: controller, target: .composerDraft(id)) { start(id) }
    }
}

@MainActor
extension OrchestratorDictation {
    var lane: ComposerDictationLane {
        ComposerDictationLane(controller: controller, target: .orchestratorChat, start: start)
    }
}

/// One composer's view of the app's single microphone: whether the running dictation is its own.
@MainActor
struct ComposerDictationLane {
    let controller: VoiceInputController
    let target: VoiceInputTarget
    let start: () -> Void

    var isActive: Bool {
        controller.target == target
    }

    /// The recording strip replaces the field while this composer's dictation runs.
    var showsStrip: Bool {
        isActive && controller.phase != .idle
    }
}

/// The microphone next to a composer's field; the transcript lands in that field.
struct ComposerMicButton: View {
    let lane: ComposerDictationLane

    var body: some View {
        if lane.controller.isAvailable {
            Button(action: lane.start) {
                Image(systemName: "mic").font(.body).frame(width: 30, height: 30)
            }
            .buttonStyle(.borderless)
            .disabled(lane.controller.phase != .idle)
            .help(String(localized: "Diktieren", bundle: .main))
            .accessibilityLabel(String(localized: "Nachricht diktieren", bundle: .main))
        }
    }
}

extension View {
    /// Hands the finished transcript to the composer (insert or send) and cancels a dictation whose
    /// composer went away, since nobody could see it holding the microphone.
    func composerDictation(
        _ lane: ComposerDictationLane?, deliver: @escaping (_ text: String, _ sends: Bool) -> Void,
    ) -> some View {
        onDisappear {
            if let lane, lane.isActive {
                lane.controller.cancel()
            }
        }
        .onChange(of: lane?.controller.phase) { _, phase in
            guard phase == .preview, let lane,
                  let result = lane.controller.consumeDraftTranscript(for: lane.target) else { return }
            deliver(result.text, result.sends)
        }
    }
}
