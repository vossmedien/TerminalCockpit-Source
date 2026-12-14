@preconcurrency import AVFoundation
import Foundation
import VoiceConversationFeature

/// A hearing test for the two ways the Mac can play answers: through the voice-processing unit the
/// conversation uses (echo cancellation), or through a plain engine. A multi-output device mutes the
/// app by a tap; whether that tap catches voice-processing output is open (29.09.), so the user hears
/// both and says which arrives.
@MainActor
public enum VoiceOutputTest {
    public enum Path: String, Sendable {
        case voiceProcessing
        case plain
    }

    /// Plays 1.2 s of a 440 Hz tone on that path, the same tone on both.
    public static func play(_ path: Path) async throws {
        if path == .voiceProcessing, await !(AVCaptureDevice.requestAccess(for: .audio)) {
            throw VoiceConversationFailure.microphoneDenied
        }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        var format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)
        if path == .voiceProcessing {
            // As in the conversation: input and output of VoiceProcessingIO share one mono client format.
            try engine.inputNode.setVoiceProcessingEnabled(true)
            let rate = engine.inputNode.inputFormat(forBus: 0).sampleRate
            guard rate > 0 else { throw VoiceConversationFailure.audioUnavailable }
            format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: format)
        }
        guard let format, let buffer = tone(format) else { throw VoiceConversationFailure.audioUnavailable }
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()
        defer { engine.stop() }
        #if os(macOS)
            let output = VoiceOutputRoute.current()?.name ?? "unknown"
        #else
            let output = "iPhone"
        #endif
        voiceLogger.notice("voice output test \(path.rawValue, privacy: .public) on \(output, privacy: .public)")
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { @Sendable _ in }
        player.play()
        try await Task.sleep(for: .milliseconds(1400))
        player.stop()
    }

    private static func tone(_ format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let count = AVAudioFrameCount(format.sampleRate * 1.2)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let samples = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = count
        let fadeFrames = format.sampleRate * 0.03
        for index in 0 ..< Int(count) {
            let fade = min(1, Double(min(index, Int(count) - index)) / fadeFrames)
            samples[index] = Float(sin(2 * Double.pi * 440 * Double(index) / format.sampleRate) * 0.2 * fade)
        }
        return buffer
    }
}
