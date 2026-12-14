@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Speech
import VoiceInputFeature

final class SpeechAudioBufferConverter: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let lock = NSLock()
    private var nextOutputFrame: AVAudioFramePosition = 0

    init(inputFormat: AVAudioFormat, outputFormat: AVAudioFormat) throws {
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw VoiceInputServiceError(.audioInputUnavailable)
        }
        self.converter = converter
        self.inputFormat = inputFormat
        self.outputFormat = outputFormat
    }

    func convert(_ input: AVAudioPCMBuffer) throws -> [AnalyzerInput] {
        lock.lock()
        defer { lock.unlock() }

        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 32
        let output = try makeOutputBuffer(capacity: capacity)
        let inputState = ConversionInputState(buffer: input)
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if inputState.isConsumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            inputState.isConsumed = true
            inputStatus.pointee = .haveData
            return inputState.buffer
        }
        try validate(status: status, error: conversionError)
        return analyzerInput(from: output).map { [$0] } ?? []
    }

    func flush() throws -> [AnalyzerInput] {
        lock.lock()
        defer { lock.unlock() }

        var inputs: [AnalyzerInput] = []
        while true {
            let output = try makeOutputBuffer(capacity: 4096)
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                inputStatus.pointee = .endOfStream
                return nil
            }
            try validate(status: status, error: conversionError)
            if let input = analyzerInput(from: output) {
                inputs.append(input)
            }
            if status == .endOfStream || output.frameLength == 0 {
                return inputs
            }
        }
    }

    private func makeOutputBuffer(capacity: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            throw VoiceInputServiceError(.audioInputUnavailable)
        }
        return buffer
    }

    private func validate(status: AVAudioConverterOutputStatus, error: NSError?) throws {
        if status == .error || error != nil {
            throw VoiceInputServiceError(.audioInputUnavailable)
        }
    }

    private func analyzerInput(from buffer: AVAudioPCMBuffer) -> AnalyzerInput? {
        guard buffer.frameLength > 0 else { return nil }
        let timescale = CMTimeScale(outputFormat.sampleRate.rounded())
        let startTime = CMTime(value: nextOutputFrame, timescale: timescale)
        nextOutputFrame += AVAudioFramePosition(buffer.frameLength)
        return AnalyzerInput(buffer: buffer, bufferStartTime: startTime)
    }
}

private final class ConversionInputState: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    var isConsumed = false

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }
}
