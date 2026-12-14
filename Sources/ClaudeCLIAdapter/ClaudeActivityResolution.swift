import Foundation

/// Whether a Claude tile works, waits for a permission or is idle, and which report said so.
///
/// The hooks are Claude's own statement and come first. Two gaps remain, where the transcript
/// decides instead: Claude runs no hook when the user interrupts a turn (Esc), so a "working"
/// report followed by newer transcript records of an ended turn is over; and before the first
/// hook of the current process there is nothing else to go by.
public struct ClaudeActivityResolution: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case hook(event: String, notification: String?)
        case transcript
    }

    public let isWorking: Bool
    public let isBlocked: Bool
    public let source: Source
    /// When the deciding report was written.
    public let reportedAt: Date?

    public static func resolve(
        hook: ClaudeHookState?, transcript: ClaudeTranscript?, processStart: Date? = nil, now: Date = Date(),
    ) -> Self {
        let transcriptActive = transcript?.isActive(now: now, processStart: processStart) ?? false
        let fromTranscript = Self(
            isWorking: transcriptActive, isBlocked: false, source: .transcript,
            reportedAt: transcript?.modifiedAt,
        )
        guard let hook, let activity = hook.activity else { return fromTranscript }
        let source = Source.hook(event: hook.event, notification: hook.notification)
        let transcriptIsNewer = (transcript?.lastActivity).map { $0 > hook.reportedAt } ?? false
        switch activity {
        case .working:
            if transcriptIsNewer, transcript?.isWorking == false {
                return fromTranscript
            }
            return Self(isWorking: true, isBlocked: false, source: source, reportedAt: hook.reportedAt)
        case .blocked:
            if transcriptIsNewer, transcript?.isWorking == true {
                return fromTranscript
            }
            return Self(isWorking: false, isBlocked: true, source: source, reportedAt: hook.reportedAt)
        case .idle:
            // A goal continuation starts its next turn without a prompt hook.
            if transcriptIsNewer, transcriptActive, transcript?.isWorking == true {
                return fromTranscript
            }
            return Self(isWorking: false, isBlocked: false, source: source, reportedAt: hook.reportedAt)
        }
    }
}
