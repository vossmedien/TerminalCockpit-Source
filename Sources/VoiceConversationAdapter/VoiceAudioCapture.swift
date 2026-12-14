@preconcurrency import AVFoundation
import Foundation
import VoiceConversationFeature

/// Lives exclusively on AVAudioEngine's tap callback. One converter per capture session.
final class VoiceAudioCapture: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let format: AVAudioFormat
    private let output: @Sendable (Data, Float) -> Void

    init?(input: AVAudioFormat, output: @escaping @Sendable (Data, Float) -> Void) {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 24000,
            channels: 1,
            interleaved: true,
        ),
            let converter = AVAudioConverter(from: input, to: format) else { return nil }
        self.converter = converter
        self.format = format
        self.output = output
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * 24000 / buffer.format.sampleRate) + 32)
        guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var consumed = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow; return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, converted.frameLength > 0, let samples = converted.int16ChannelData?[0] else { return }
        let count = Int(converted.frameLength)
        var energy: Float = 0
        for index in 0 ..< count {
            let value = Float(samples[index]) / 32768
            energy += value * value
        }
        let data = Data(bytes: samples, count: count * MemoryLayout<Int16>.size)
        output(data, VoiceLevel.normalized(rms: sqrt(energy / Float(count))))
    }

    /// Construct this callback outside MainActor. AVAudioEngine calls it on its audio queue;
    /// a closure created inside the controller would inherit MainActor and trap in Swift 6.
    func callback() -> AVAudioNodeTapBlock {
        { [self] buffer, _ in process(buffer) }
    }
}
