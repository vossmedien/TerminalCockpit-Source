@preconcurrency import AVFoundation
import Foundation
import VoiceConversationFeature

extension AppleVoiceDuplexAudio {
    public var outputNotice: String? {
        #if os(macOS)
            VoiceOutputRoute.current()?.notice
        #else
            nil
        #endif
    }

    var outputDescription: String {
        #if os(macOS)
            guard let route = VoiceOutputRoute.current() else { return "unknown" }
            let volume = route.volume.map { String(format: "%.2f", $0) } ?? "?"
            return "\(route.name) muted=\(route.isMuted) volume=\(volume) aggregate=\(route.isAggregate)"
        #else
            return "iOS session route"
        #endif
    }

    /// 180 ms of a soft 660 Hz tone with fades, through the same player as the answers.
    public func playCue() {
        let count = 4320
        var data = Data(capacity: count * 2)
        for index in 0 ..< count {
            let fade = min(1, Double(min(index, count - index)) / 720)
            let sample = sin(2 * Double.pi * 660 * Double(index) / 24000) * 0.12 * fade
            var value = Int16(sample * 32767).littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        try? play(data)
    }

    func markVoiced(_ count: Int) {
        if voicedFrames == 0 {
            voiceLogger.notice("voice playback started")
        }
        voicedFrames += count
        onPlayback?(true)
    }
}
