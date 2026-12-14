import CompanionAPI
import Foundation

public enum CompanionMirrorSelection {
    public static let recentWindow = CompanionCommandResult.retention

    public static func includes(isOpen: Bool, isRunning: Bool, lastActivity: Date, now: Date) -> Bool {
        isOpen || isRunning || now.timeIntervalSince(lastActivity) < recentWindow
    }
}
