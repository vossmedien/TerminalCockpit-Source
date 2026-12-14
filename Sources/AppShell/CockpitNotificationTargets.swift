import Foundation
import Observation
import UserNotifications

/// Where the Cockpit's notifications may go (TC#127): the Mac's Notification Center and the iPhone
/// companion, switched apart. The one place that reads the switch: every macOS notification is added
/// through `add(_:completion:)`, every iPhone alert asks `reachesPhone`. The inbox, the question popups
/// in the window and the API stay as they are, so a question remains answerable with both off.
@MainActor
@Observable
final class CockpitNotificationTargets {
    static let shared = CockpitNotificationTargets()
    nonisolated static let macKey = "cockpit.notifications.mac-enabled"
    nonisolated static let phoneKey = "cockpit.notifications.iphone-enabled"

    @ObservationIgnored private let defaults: UserDefaults
    /// Clears what the Cockpit already showed when the Mac is switched off; a fake in tests.
    @ObservationIgnored private let withdrawShown: @MainActor () -> Void
    private(set) var mac: Bool
    private(set) var phone: Bool

    init(
        defaults: UserDefaults = .cockpit,
        withdrawShown: @escaping @MainActor () -> Void = CockpitNotificationTargets.withdrawAll,
    ) {
        self.defaults = defaults
        self.withdrawShown = withdrawShown
        mac = Self.isOn(Self.macKey, in: defaults)
        phone = Self.isOn(Self.phoneKey, in: defaults)
    }

    func setMac(_ isOn: Bool) {
        mac = isOn
        defaults.set(isOn, forKey: Self.macKey)
        CockpitOrchestrationLog.logger.notice("notification target mac \(isOn ? "on" : "off", privacy: .public)")
        if !isOn {
            withdrawShown()
        }
    }

    func setPhone(_ isOn: Bool) {
        phone = isOn
        defaults.set(isOn, forKey: Self.phoneKey)
        CockpitOrchestrationLog.logger.notice("notification target iphone \(isOn ? "on" : "off", privacy: .public)")
    }

    /// Both targets are on until the user switches one off; the value survives a restart.
    nonisolated static func isOn(_ key: String, in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    /// Whether a question or milestone may ring on the iPhone. Off, questions are still mirrored
    /// (answerable in the app), only marked as needing no attention.
    nonisolated static func reachesPhone(defaults: UserDefaults = .cockpit) -> Bool {
        isOn(phoneKey, in: defaults)
    }

    /// Whether the Cockpit may show anything in the Mac's Notification Center; read before work that
    /// only prepares a notification (a dialog's buttons), so nothing is prepared while off.
    nonisolated static func reachesMac(defaults: UserDefaults = .cockpit) -> Bool {
        isOn(macKey, in: defaults)
    }

    /// Adds `request` to Notification Center unless the Mac is switched off. Returns false, without
    /// calling `completion`, when it was held back.
    @discardableResult
    nonisolated static func add(
        _ request: UNNotificationRequest, completion: @escaping @Sendable (Error?) -> Void = { _ in },
    ) -> Bool {
        submit(request, defaults: .cockpit, completion: completion) {
            UNUserNotificationCenter.current().add($0, withCompletionHandler: $1)
        }
    }

    /// `add` with its defaults and Notification Center passed in (tests).
    nonisolated static func submit(
        _ request: UNNotificationRequest, defaults: UserDefaults,
        completion: @escaping @Sendable (Error?) -> Void,
        to center: (UNNotificationRequest, @escaping @Sendable (Error?) -> Void) -> Void,
    ) -> Bool {
        guard reachesMac(defaults: defaults) else {
            // Info, not notice: an open question's banner is offered again with every question loop.
            CockpitOrchestrationLog.logger.info(
                "notification held back, mac off: \(request.identifier, privacy: .public)",
            )
            return false
        }
        center(request, completion)
        return true
    }

    /// Every notification of this app is the Cockpit's: switched off, none stays in Notification Center,
    /// and no later notice merges silently into one that is gone.
    static func withdrawAll() {
        CockpitSessionNotices.posted.removeAll()
        CockpitSessionNotices.rested.removeAll()
        removeAll()
    }

    nonisolated static func removeAll() {
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
    }
}
