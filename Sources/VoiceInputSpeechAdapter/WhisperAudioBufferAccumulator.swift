@preconcurrency import AVFoundation
import Foundation
import VoiceInputFeature

final class WhisperAudioBufferAccumulator: @unchecked Sendable {
    static let sampleRate = 16000.0
    /// Capacity reserved up front; the buffer grows beyond it for longer dictations.
    static let reservedDurationSeconds = 60.0

    private let converter: AVAudioConverter
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let maximumSampleCount: Int?
    private let lock = NSLock()
    private var samples: [Float] = []
    private var failed = false

    init(
        inputFormat: AVAudioFormat,
        maximumDurationSeconds: Double? = nil,
    ) throws {
        if let maximumDurationSeconds, !maximumDurationSeconds.isFinite || maximumDurationSeconds <= 0 {
            throw VoiceInputServiceError(.audioInputUnavailable)
        }
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: 1,
            interleaved: false,
        ), let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw VoiceInputServiceError(.audioInputUnavailable)
        }
        self.inputFormat = inputFormat
        self.outputFormat = outputFormat
        self.converter = converter
        maximumSampleCount = maximumDurationSeconds.map { max(1, Int(Self.sampleRate * $0)) }
        samples.reserveCapacity(maximumSampleCount ?? Int(Self.sampleRate * Self.reservedDurationSeconds))
    }

    func append(_ input: AVAudioPCMBuffer) throws {
        lock.lock()
        defer { lock.unlock() }
        do {
            try convert(input)
        } catch {
            failed = true
            throw error
        }
    }

    func finish() throws -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else {
            throw VoiceInputServiceError(.audioInputUnavailable)
        }
        try flush()
        let result = samples
        samples.removeAll(keepingCapacity: false)
        return result
    }

    func discard() {
        lock.lock()
        samples.removeAll(keepingCapacity: false)
        failed = true
        lock.unlock()
    }

    private func convert(_ input: AVAudioPCMBuffer) throws {
        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 32
        let output = try makeOutputBuffer(capacity: capacity)
        let state = WhisperConversionInputState(buffer: input)
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if state.isConsumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            state.isConsumed = true
            inputStatus.pointee = .haveData
            return state.buffer
        }
        try validate(status: status, error: conversionError)
        try appendSamples(from: output)
    }

    private func flush() throws {
        while true {
            let output = try makeOutputBuffer(capacity: 4096)
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                inputStatus.pointee = .endOfStream
                return nil
            }
            try validate(status: status, error: conversionError)
            try appendSamples(from: output)
            if status == .endOfStream || output.frameLength == 0 {
                return
            }
        }
    }

    private func makeOutputBuffer(capacity: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            throw VoiceInputServiceError(.audioInputUnavailable)
        }
        return buffer
    }

    private func appendSamples(from buffer: AVAudioPCMBuffer) throws {
        guard buffer.frameLength > 0, let channel = buffer.floatChannelData?.pointee else { return }
        let frameCount = Int(buffer.frameLength)
        if let maximumSampleCount, frameCount > maximumSampleCount - samples.count {
            throw VoiceInputServiceError(.recordingLimitReached)
        }
        samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: frameCount))
    }

    private func validate(status: AVAudioConverterOutputStatus, error: NSError?) throws {
        if status == .error || error != nil {
            throw VoiceInputServiceError(.audioInputUnavailable)
        }
    }
}

private final class WhisperConversionInputState: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    var isConsumed = false

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }
}
