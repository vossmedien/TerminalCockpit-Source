import Foundation

/// The orb's own clock. Its phase advances by each frame's step at a speed that eases toward the
/// state's target, so a change of state or voice level never makes the motion jump; the absolute
/// time (≈ 8·10⁸ s) times a changing speed did, which read as far too fast.
struct VoiceOrbMotion: Equatable {
    /// Seconds of steady time, for breathing.
    private(set) var time: Double = 0
    /// Integrated motion phase: drift, swirl, rings and orbiters follow it.
    private(set) var phase: Double = 0
    private(set) var speed: Double = 0.4
    /// The voice level, quick to rise and slower to fall.
    private(set) var level: Double = 0
    private var last: Date?

    static let maximumStep: TimeInterval = 0.1
    static let speedEasing: TimeInterval = 0.8
    static let levelRise: TimeInterval = 0.06
    static let levelFall: TimeInterval = 0.35

    mutating func advance(to now: Date, targetSpeed: Double, targetLevel: Double) {
        let step = last.map { min(Self.maximumStep, max(0, now.timeIntervalSince($0))) } ?? 0
        last = now
        guard step > 0 else { return }
        time += step
        speed += (targetSpeed - speed) * (1 - exp(-step / Self.speedEasing))
        phase += step * speed
        let easing = targetLevel > level ? Self.levelRise : Self.levelFall
        level += (targetLevel - level) * (1 - exp(-step / easing))
    }
}

/// Held by the view and advanced while rendering; not observed, so advancing redraws nothing itself.
final class VoiceOrbClock {
    var motion = VoiceOrbMotion()
}

public enum VoiceLevel {
    /// RMS of a buffer (0…1) as 0…1 over −50…−10 dBFS, how loud speech sounds rather than its energy.
    public static func normalized(rms: Float) -> Float {
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        return min(1, max(0, (decibels + 50) / 40))
    }

    /// Speech above −36 dBFS keeps the conversation active, as the former linear threshold did.
    public static let activity: Float = 0.35
}
