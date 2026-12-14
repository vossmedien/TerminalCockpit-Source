import Foundation

/// The state the conversation window shows. The raw phase flickers: "Einen Moment" came after
/// 0.65 s of any pause, and speaking fell back to listening in every gap between audio packets.
/// A shown state stays at least `minimumShown`; speaking is kept `speakingTail` past its last packet.
struct VoicePhaseHold {
    typealias Phase = VoiceConversationController.Phase

    static let silenceBeforeThinking: TimeInterval = 1.2
    static let minimumShown: TimeInterval = 0.3
    static let speakingTail: TimeInterval = 0.5

    private(set) var shown: Phase = .idle
    private var shownSince = Date.distantPast
    private var speakingUntil = Date.distantPast

    mutating func update(_ raw: Phase, now: Date) -> Phase {
        if raw == .speaking {
            speakingUntil = now.addingTimeInterval(Self.speakingTail)
        }
        let target = Self.isImmediate(raw) || raw == .speaking || now >= speakingUntil ? raw : Phase.speaking
        guard target != shown else { return shown }
        guard Self.isImmediate(target) || now.timeIntervalSince(shownSince) >= Self.minimumShown else { return shown }
        shown = target
        shownSince = now
        return shown
    }

    /// The user's own acts and the end of the conversation show at once.
    private static func isImmediate(_ phase: Phase) -> Bool {
        switch phase {
        case .idle, .muted, .closing, .failed: true
        default: false
        }
    }
}

/// Held by the status view and advanced while rendering, like the orb's clock.
final class VoicePhaseHolder {
    var hold = VoicePhaseHold()
}
