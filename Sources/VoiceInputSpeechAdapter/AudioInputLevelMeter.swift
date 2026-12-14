@preconcurrency import AVFoundation
import Foundation

final class AudioInputLevelMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var lastEmissionUptime = -Double.infinity
    private let minimumEmissionInterval = 0.08

    func measure(_ buffer: AVAudioPCMBuffer) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastEmissionUptime >= minimumEmissionInterval,
              let channels = buffer.floatChannelData,
              buffer.frameLength > 0
        else {
            return nil
        }
        lastEmissionUptime = now
        let channelCount = Int(buffer.format.channelCount)
        let frameCount = Int(buffer.frameLength)
        var squareSum = 0.0
        var sampleCount = 0
        for channel in 0 ..< channelCount {
            for frame in stride(from: 0, to: frameCount, by: 8) {
                let sample = Double(channels[channel][frame])
                squareSum += sample * sample
                sampleCount += 1
            }
        }
        guard sampleCount > 0 else { return 0 }
        let rootMeanSquare = sqrt(squareSum / Double(sampleCount))
        guard rootMeanSquare > 0 else { return 0 }
        let decibels = 20 * log10(rootMeanSquare)
        return min(1, max(0, (decibels + 60) / 60))
    }
}
