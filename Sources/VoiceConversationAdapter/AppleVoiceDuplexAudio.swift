@preconcurrency import AVFoundation
import Foundation
import OSLog
import VoiceConversationFeature

let voiceLogger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "voice")

@MainActor
public final class AppleVoiceDuplexAudio: VoiceDuplexAudio {
    public var onInput: (@MainActor (Data, Float) -> Void)?
    public var onPlayback: (@MainActor (Bool) -> Void)?
    public var onInterruption: (@MainActor (String) -> Void)?
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var capture: VoiceAudioCapture?
    private var muted = false
    private var playbackGeneration = UUID()
    private var captureGeneration = UUID()
    private var queuedFrames = 0
    var voicedFrames = 0
    private var playbackPrimingTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private let playbackFormat = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)

    static let maximumQueuedFrames = 24000 * 30

    public init() {}

    public func start() async throws {
        guard engine == nil else { return }
        let attempt = UUID()
        captureGeneration = attempt
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw VoiceConversationFailure.microphoneDenied }
        guard captureGeneration == attempt else { throw CancellationError() }
        #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
        #endif
        do { try configureEngine() }
        catch { stop(); throw VoiceConversationFailure.audioUnavailable }
        let output = outputDescription
        voiceLogger.notice("voice audio started, output \(output, privacy: .public)")
    }

    private func configureEngine() throws {
        guard let playbackFormat else { throw VoiceConversationFailure.audioUnavailable }
        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        // Voice processing performs acoustic echo cancellation before sending microphone audio to the provider.
        try input.setVoiceProcessingEnabled(true)
        let hardware = input.inputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate, channels: 1)
        else { throw VoiceConversationFailure.audioUnavailable }
        let player = AVAudioPlayerNode()
        self.player = player
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
        // VoiceProcessingIO requires the same client format on input and output. Its macOS
        // aggregate hardware format can contain loopback channels; capture only mono speech.
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: format)
        let epoch = captureGeneration
        guard let capture = VoiceAudioCapture(input: format, output: { [weak self] data, level in
            Task { @MainActor in self?.captured(data, level: level, epoch: epoch) }
        }) else { throw VoiceConversationFailure.audioUnavailable }
        self.capture = capture
        input.installTap(onBus: 0, bufferSize: 960, format: format, block: capture.callback())
        engine.prepare()
        try engine.start()
        observeChanges(engine)
    }

    private func captured(_ data: Data, level: Float, epoch: UUID) {
        guard captureGeneration == epoch, engine?.isRunning == true else { return }
        onInput?(muted ? Data(repeating: 0, count: data.count) : data, muted ? 0 : level)
    }

    public func play(_ data: Data) throws {
        guard let playbackFormat else { throw VoiceConversationFailure.audioUnavailable }
        guard let player, engine?.isRunning == true, !data.isEmpty, data.count % 2 == 0 else { return }
        let count = data.count / 2
        // The provider streams faster than real time, so a long answer queues far more than 2 s, and
        // that bound ended the conversation. Bound it to 30 s and drop past that: a stalled device
        // must not build an old-answer backlog, and an interruption clears the queue anyway.
        guard queuedFrames + count <= Self.maximumQueuedFrames else {
            voiceLogger.notice("voice playback queue full, packet dropped")
            return
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(count)),
              let samples = buffer.floatChannelData?[0] else { throw VoiceConversationFailure.audioUnavailable }
        data.withUnsafeBytes { bytes in
            for index in 0 ..< count {
                let raw = bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                samples[index] = Float(Int16(littleEndian: raw)) / 32768
            }
        }
        // Preserve quiet gaps in the timeline without treating continuous silence as speech.
        let audible = (0 ..< count).contains(where: { abs(samples[$0]) > 0.0003 })
        buffer.frameLength = AVAudioFrameCount(count)
        queuedFrames += count
        let epoch = playbackGeneration
        if audible {
            markVoiced(count)
        }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { @Sendable [weak self] _ in
            Task { @MainActor in
                guard let self, self.playbackGeneration == epoch else { return }
                self.queuedFrames = max(0, self.queuedFrames - count)
                if audible {
                    self.voicedFrames = max(0, self.voicedFrames - count)
                }
                if self.voicedFrames == 0 {
                    self.onPlayback?(false)
                }
                if self.queuedFrames == 0 {
                    self.player?.pause()
                }
            }
        }
        startBufferedPlayback()
    }

    private func startBufferedPlayback() {
        guard let player, !player.isPlaying else { return }
        // Prime 120 ms after startup/underrun, preserving every sample and quiet gap. Short
        // utterances also start after the deadline instead of waiting for another packet.
        if queuedFrames >= 2880 {
            playbackPrimingTask?.cancel()
            playbackPrimingTask = nil
            player.play()
        } else if playbackPrimingTask == nil {
            let epoch = playbackGeneration
            playbackPrimingTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, let self, playbackGeneration == epoch else { return }
                playbackPrimingTask = nil
                if queuedFrames > 0, engine?.isRunning == true {
                    self.player?.play()
                }
            }
        }
    }

    public func interruptPlayback() {
        playbackGeneration = UUID()
        playbackPrimingTask?.cancel()
        playbackPrimingTask = nil
        player?.stop()
        queuedFrames = 0
        voicedFrames = 0
        onPlayback?(false)
    }

    public func setMuted(_ muted: Bool) {
        self.muted = muted
    }

    public func stop() {
        captureGeneration = UUID()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
        playbackGeneration = UUID()
        playbackPrimingTask?.cancel()
        playbackPrimingTask = nil
        player?.stop()
        if capture != nil {
            engine?.inputNode.removeTap(onBus: 0)
        }
        engine?.stop()
        capture = nil
        player = nil
        engine = nil
        queuedFrames = 0
        voicedFrames = 0
        muted = false
        onPlayback?(false)
        #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    private func observeChanges(_ engine: AVAudioEngine) {
        let center = NotificationCenter.default
        observers
            .append(center
                .addObserver(
                    forName: .AVAudioEngineConfigurationChange,
                    object: engine,
                    queue: .main,
                ) { [weak self] _ in
                    Task { @MainActor in
                        self?.onInterruption?("Audiogerät gewechselt. Bitte das Gespräch fortsetzen.")
                    }
                })
        #if os(iOS)
            observers.append(center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main,
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.onInterruption?("Audio wurde durch das System unterbrochen. Bitte das Gespräch fortsetzen.")
                }
            })
        #endif
    }
}
