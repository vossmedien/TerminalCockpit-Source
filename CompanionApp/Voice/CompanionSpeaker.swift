import AVFoundation
import Foundation

/// Speaks the orchestrator's replies. Uses the best installed German system voice; when the user
/// stored an OpenAI key, it uses OpenAI speech instead and falls back to the system voice on error.
@MainActor
final class CompanionSpeaker: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    var onFinish: () -> Void = {}
    private let synthesizer = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private var task: Task<Void, Never>?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String) {
        stop()
        if let key = CompanionKeychain.read(.openAI), !key.isEmpty {
            task = Task { [weak self] in
                do {
                    let audio = try await OpenAISpeech.synthesize(text, key: key)
                    guard !Task.isCancelled else { return }
                    self?.play(audio)
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.speakWithSystemVoice(text)
                }
            }
        } else {
            speakWithSystemVoice(text)
        }
    }

    func stop() {
        task?.cancel()
        player?.stop()
        player = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    private func speakWithSystemVoice(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.bestGermanVoice()
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        synthesizer.speak(utterance)
    }

    private func play(_ audio: Data) {
        do {
            let player = try AVAudioPlayer(data: audio)
            player.delegate = self
            self.player = player
            player.play()
        } catch {
            onFinish()
        }
    }

    static func bestGermanVoice() -> AVSpeechSynthesisVoice? {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("de") }
            .max { $0.quality.rawValue < $1.quality.rawValue }
            ?? AVSpeechSynthesisVoice(language: "de-DE")
    }

    nonisolated func speechSynthesizer(_: AVSpeechSynthesizer, didFinish _: AVSpeechUtterance) {
        Task { @MainActor in onFinish() }
    }

    nonisolated func audioPlayerDidFinishPlaying(_: AVAudioPlayer, successfully _: Bool) {
        Task { @MainActor in onFinish() }
    }
}

/// OpenAI text to speech; only used with a key the user stored on this device.
enum OpenAISpeech {
    static let modelKey = "companion.voice.openai-model"
    static let defaultModel = "gpt-4o-mini-tts"

    static func synthesize(_ text: String, key: String) async throws -> Data {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/audio/speech")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let model = UserDefaults.standard.string(forKey: modelKey) ?? defaultModel
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "voice": "alloy", "input": text, "response_format": "mp3",
            "instructions": "Sprich ruhig, klar und freundlich auf Deutsch.",
        ])
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }
}
