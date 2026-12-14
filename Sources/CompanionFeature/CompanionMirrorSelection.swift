import CompanionAPI
import Foundation

/// Which of the Mac's sessions the iPhone mirror carries. It held all 1,478 sessions the Mac ever
/// listed for some 25 open ones (10.11.2026): one change common to all rewrote every record, and the
/// hourly inventory read the zone for 21 minutes. The iPhone shows open and running sessions; its
/// history (`CompanionCommands+SessionHistory`) pairs the instructions it sent, kept for a day
/// (`CompanionCommandResult.retention`), with their session, and lists that session's replies.
public enum CompanionMirrorSelection {
    public static let recentWindow = CompanionCommandResult.retention

    public static func includes(isOpen: Bool, isRunning: Bool, lastActivity: Date, now: Date) -> Bool {
        isOpen || isRunning || now.timeIntervalSince(lastActivity) < recentWindow
    }
}
