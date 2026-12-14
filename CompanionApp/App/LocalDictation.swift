import Foundation
import Observation

/// On-device dictation with its real input level. It never sends anything itself.
@MainActor @Observable
final class LocalDictation {
    private(set) var capturing = false
    private(set) var recording = false
    private(set) var partial = ""
    private(set) var level: Float = 0
    private(set) var error: String?
    @ObservationIgnored private var transcriber: LiveTranscriber?
    @ObservationIgnored private var generation = UUID()

    func start() async {
        guard !capturing else { return }
        let token = UUID()
        generation = token
        capturing = true
        recording = false
        partial = ""
        error = nil
        let transcriber = LiveTranscriber()
        self.transcriber = transcriber
        transcriber.onTranscript = { [weak self] text in
            guard let self, generation == token else { return }
            partial = text
        }
        transcriber.onLevel = { [weak self] level in
            guard let self, generation == token else { return }
            self.level = level
        }
        transcriber.onFailure = { [weak self] message in
            guard let self, generation == token else { return }
            recording = false
            capturing = false
            error = message
        }
        do {
            try await transcriber.start()
            guard generation == token else {
                await transcriber.cancel()
                return
            }
            recording = true
        } catch {
            guard generation == token else { return }
            capturing = false
            recording = false
            self.transcriber = nil
            self.error = error.localizedDescription
        }
    }

    func finish() async -> String {
        guard let transcriber else { return "" }
        let token = generation
        recording = false
        capturing = true
        let text = await transcriber.finish()
        guard generation == token else { return "" }
        self.transcriber = nil
        capturing = false
        partial = ""
        return text
    }

    func cancel() async {
        generation = UUID()
        let transcriber = transcriber
        self.transcriber = nil
        capturing = false
        recording = false
        partial = ""
        await transcriber?.cancel()
    }
}
