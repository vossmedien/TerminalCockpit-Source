@preconcurrency import AVFoundation
import Foundation

/// Microphone audio as 16 kHz mono 16-bit PCM chunks, with an input level, from the audio thread.
final class SonioxAudioCapture: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private let outputFormat: AVAudioFormat? = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: Double(SonioxProtocol.sampleRate), channels: 1, interleaved: true,
    )
    var onChunk: (@Sendable (Data) -> Void)?
    var onLevel: (@Sendable (Double) -> Void)?

    var inputDeviceName: String {
        AVCaptureDevice.default(for: .audio)?.localizedName ?? "Mikrofon"
    }

    func start() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, let outputFormat,
              let converter = AVAudioConverter(from: format, to: outputFormat)
        else {
            throw CaptureError.unavailable
        }
        self.converter = converter
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            self?.handle(buffer)
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        converter = nil
    }

    private func handle(_ buffer: AVAudioPCMBuffer) {
        onLevel?(Self.level(of: buffer))
        guard let converter, let outputFormat else { return }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, output.frameLength > 0, let samples = output.int16ChannelData else { return }
        onChunk?(Data(bytes: samples[0], count: Int(output.frameLength) * 2))
    }

    /// Root mean square of the first channel, scaled to 0…1 for the level meter.
    static func level(of buffer: AVAudioPCMBuffer) -> Double {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        for index in 0 ..< count {
            sum += data[0][index] * data[0][index]
        }
        let rms = (sum / Float(count)).squareRoot()
        return Double(min(1, rms * 8))
    }

    enum CaptureError: Error {
        case unavailable
    }
}
