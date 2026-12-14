import CockpitInboxFeature
import CoreDomain
import Foundation
import ReleaseChannelFeature
import SwiftUI

extension CockpitRootView {
    /// Types the words into the target session while they are spoken.
    func typeLiveDictation(_ text: String) {
        let phase = voiceInputController.phase
        guard typesDictationLive, phase == .recording || phase == .processing, !text.isEmpty,
              let sessionID = voiceInputController.targetSessionID,
              let runtime = runtimeStore.runtime(for: sessionID), runtime.lifecycle.isRunning
        else { return }
        let payload = liveDictation.payload(showing: text, in: sessionID)
        guard !payload.isEmpty else { return }
        try? runtime.lifecycle.send(payload)
    }

    /// What the finished dictation still has to send: only the difference to the live text,
    /// or the whole transcript when nothing was typed live.
    func deliveryPayload(for pending: VoiceInputController.PendingDelivery) -> Data {
        guard liveDictation.sessionID == pending.sessionID, !liveDictation.isEmpty else {
            liveDictation.reset()
            return VoiceInputTerminalDelivery.payload(for: pending)
        }
        var payload = liveDictation.payload(showing: pending.transcript, in: pending.sessionID)
        liveDictation.reset()
        if pending.action == .send {
            payload.append(0x0D)
        }
        return payload
    }

    /// A dictation that ended without delivery takes its live text back; after a failure the
    /// words stay, so nothing already said is lost.
    func endLiveDictation(after previous: VoiceInputController.Phase) {
        guard voiceInputController.phase == .idle else { return }
        guard previous != .failed, let erased = liveDictation.erase(),
              let runtime = runtimeStore.runtime(for: erased.sessionID), runtime.lifecycle.isRunning
        else {
            liveDictation.reset()
            return
        }
        try? runtime.lifecycle.send(erased.payload)
    }
}

/// A visible live transcript has already been recognized; sending it must not start a second
/// full transcription. The precision setting still applies when no live text is presented.
enum LiveDictationPolicy {
    static func transcribesAgain(precise: Bool, liveTextVisible: Bool) -> Bool {
        precise && !liveTextVisible
    }
}

/// Connects the dictation to the terminal: live words while speaking, the rest when done.
struct VoiceDeliveryModifier: ViewModifier {
    let controller: VoiceInputController
    let typeLive: (String) -> Void
    let deliver: (VoiceInputController.PendingDelivery) -> Void
    let end: (VoiceInputController.Phase) -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: controller.partialTranscript) { _, text in typeLive(text) }
            .onChange(of: controller.pendingDelivery) {
                guard let pending = controller.pendingDelivery else { return }
                deliver(pending)
            }
            .onChange(of: controller.phase) { previous, _ in end(previous) }
    }
}
