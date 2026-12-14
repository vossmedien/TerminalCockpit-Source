import AppKit
import CockpitProjection
import Foundation
import MacIntegration
import OSLog
import Synchronization

/// Composition of the area port (ADR 0062): one hub for the primary window, its snapshot files in the
/// state folder, the window visibility from the leases of TC#81 and the minute log. The regions
/// subscribe here; acting gates never read here (ADR 0043 point 7).
@MainActor
enum CockpitProjectionAreas {
    /// `defaults write de.exampleorg.TerminalCockpit cockpit.ui.area-subscriptions -bool false` returns
    /// to the regions' own memos and the shared rows, from the next launch on.
    nonisolated static let enabledKey = "cockpit.ui.area-subscriptions"
    static let isEnabled = UserDefaults.cockpit.object(forKey: enabledKey) as? Bool ?? true

    static let hub: CockpitProjectionHub = {
        let hub = CockpitProjectionHub(
            store: CockpitProjectionSnapshotFiles.standard,
            untilQuiet: { await CockpitInteractionQuiet.untilQuiet() },
        )
        visibility.start(hub)
        CockpitProjectionLog.startOnce(hub.counters)
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main,
        ) { _ in
            MainActor.assumeIsolated { CockpitProjectionAreas.hub.archiveAll() }
        }
        return hub
    }()

    private static let visibility = CockpitProjectionVisibility()
    /// The view state each area last projected with: state SwiftUI keeps (`@State`) and plain statics
    /// are no observable input, so a region reports them with its body.
    private static var keys: [CockpitArea: any Equatable] = [:]

    /// The hub serves the primary window; another window has its own view state and computes directly.
    static func serves(_ root: CockpitRootView) -> Bool {
        isEnabled && root.isPrimaryWindow
    }

    /// Hands `area` a fresh projection and invalidates it when the view state `key` changed.
    static func attach<Row: CockpitAreaRow, Key: Equatable>(
        _ area: CockpitArea, key: Key, archive: CockpitAreaArchive<Row>? = nil,
        minimumInterval: Duration = .zero, project: @escaping @MainActor () -> [Row],
    ) {
        let registered = hub.isRegistered(area)
        hub.register(area, archive: archive, minimumInterval: minimumInterval, project: project)
        if registered, (keys[area] as? Key) != key {
            hub.invalidate(area)
        }
        keys[area] = key
    }

    /// The tiles' facts changed: the area that derives from them projects again.
    static func tilesChanged() {
        hub.invalidate(.sidebar)
    }
}

/// The archived area snapshots, one JSON file per area under `State/Projection` (ADR 0062 point 7).
struct CockpitProjectionSnapshotFiles: CockpitAreaSnapshotStoring {
    let store: CockpitStateStore

    static var standard: Self {
        let directory = CockpitStateStore.standard.directory
            .appending(path: "Projection", directoryHint: .isDirectory)
        return Self(store: CockpitStateStore(directory: directory))
    }

    func load(_ area: CockpitArea) -> Data? {
        if case let .data(data) = store.read(area.rawValue) {
            return data
        }
        return nil
    }

    func save(_ data: Data, for area: CockpitArea) {
        store.write(data, for: area.rawValue)
    }
}

/// Reports whether a Cockpit window is on screen and the app is in front, from the leases of TC#81
/// (`CockpitLoopDemand`), at once when a window is minimized, hidden, covered, closed or shown again.
@MainActor
final class CockpitProjectionVisibility {
    private weak var hub: CockpitProjectionHub?
    private var observers: [NSObjectProtocol] = []
    private var scheduled = false

    private static let notifications: [Notification.Name] = [
        NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
        NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification,
        NSWindow.didBecomeMainNotification, NSApplication.didHideNotification,
        NSApplication.didUnhideNotification, NSApplication.didBecomeActiveNotification,
        NSApplication.didResignActiveNotification,
    ]

    func start(_ hub: CockpitProjectionHub) {
        self.hub = hub
        let center = NotificationCenter.default
        for name in Self.notifications {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.schedule() }
            }
            observers.append(observer)
        }
        report()
    }

    /// After the notification's turn: a closing window is still listed while it closes.
    private func schedule() {
        guard !scheduled else { return }
        scheduled = true
        Task { @MainActor [weak self] in
            self?.scheduled = false
            self?.report()
        }
    }

    private func report() {
        CockpitLoopDemand.observe()
        let held = CockpitLoopDemand.held()
        hub?.setWindow(visible: held.contains(.visible), focused: held.contains(.focused))
    }
}

/// One `projection-rates` line per minute in the Performance log category: projection runs and
/// skipped runs per area. One timer wakeup a minute reading the hub's counters, off the main thread.
enum CockpitProjectionLog {
    private static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "Performance")
    private static let timer = Mutex<DispatchSourceTimer?>(nil)
    private static let last = Mutex<(reading: CockpitProjectionCounters.Reading, uptime: TimeInterval)?>(nil)

    static func startOnce(_ counters: CockpitProjectionCounters) {
        timer.withLock { current in
            guard current == nil else { return }
            last.withLock { $0 = (counters.reading(), ProcessInfo.processInfo.systemUptime) }
            let source = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            source.schedule(deadline: .now() + 60, repeating: 60, leeway: .seconds(5))
            source.setEventHandler { logWindow(counters) }
            source.resume()
            current = source
        }
    }

    private static func logWindow(_ counters: CockpitProjectionCounters) {
        let now = (reading: counters.reading(), uptime: ProcessInfo.processInfo.systemUptime)
        guard let previous = last.withLock({ value in
            defer { value = now }
            return value
        }) else { return }
        let text = now.reading.line(since: previous.reading, seconds: now.uptime - previous.uptime)
        logger.notice("\(text, privacy: .public)")
    }
}
