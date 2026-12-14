import Foundation

public final class LaunchTerminationObserver: @unchecked Sendable {
    private let token: any NSObjectProtocol

    public init(
        launchMarker: LaunchMarkerStore,
        notificationCenter: NotificationCenter = .default,
        notificationName: Notification.Name,
    ) {
        // NotificationCenter strongly owns block-based registrations until they are
        // removed. Keep this clean-quit registration process-scoped even if this
        // lightweight wrapper is released during application teardown.
        token = notificationCenter.addObserver(
            forName: notificationName,
            object: nil,
            queue: .main,
        ) { _ in
            try? launchMarker.endLaunch()
        }
    }
}
