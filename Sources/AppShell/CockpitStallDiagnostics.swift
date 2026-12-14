import AppKit
import Diagnostics
import SwiftUI
import Synchronization
import TerminalSwiftTermAdapter

/// Content-free context for the main-thread stall log (TC#39): what the sidebar scroll view and the
/// workspace looked like when the main thread stopped answering or stayed busy. Views write only on
/// change; the stall monitor reads off-main, together with the pointer, the app's window bounds, the
/// body counters of the main views and the terminal feed. `CockpitPerformanceLog` reads the same
/// counters once a minute as rates.
enum CockpitStallDiagnostics {
    struct SidebarScroll: Equatable {
        var contentWidth: Int
        var contentHeight: Int
        var clipWidth: Int
        var clipHeight: Int
        var offsetY: Int
    }

    struct Counts: Equatable {
        var projects: Int
        var tiles: Int
        var runningTiles: Int
    }

    /// Counts evaluations of one view body; a relaxed atomic add, nothing else on the main thread.
    final class BodyCounter: Sendable {
        let name: String
        private let evaluations = Atomic<Int>(0)

        init(_ name: String) {
            self.name = name
        }

        var count: Int {
            evaluations.load(ordering: .relaxed)
        }

        /// Counts one body evaluation and hands `value` through unchanged, so a body wraps one of
        /// the values it builds anyway.
        func counted<Value>(_ value: Value) -> Value {
            evaluations.add(1, ordering: .relaxed)
            return value
        }
    }

    static let rootBodies = BodyCounter("body.root")
    static let workspaceBodies = BodyCounter("body.workspace")
    static let sidebarBodies = BodyCounter("body.sidebar")
    static let sidebarRowBodies = BodyCounter("body.sidebarRow")
    static let questionRowBodies = BodyCounter("body.questionRow")
    static let canvasBodies = BodyCounter("body.canvas")
    /// Admitted runs of the question loop's slots, not body evaluations; counted the same way.
    static let questionSlotRuns = BodyCounter("loop.slotRuns")

    private struct Snapshot {
        var sidebar: SidebarScroll?
        var counts: Counts?
        var questions: Int?
    }

    private static let snapshot = Mutex(Snapshot())
    private static let monitor = Mutex<MainThreadStallMonitor?>(nil)

    /// Starts the always-on monitor beside `diagnostics` once per process, synchronously from the root
    /// view's initializer, so a hang in the first layout pass is caught too; later windows change
    /// nothing. Hands the store through.
    static func starting(with diagnostics: DiagnosticStore?) -> DiagnosticStore? {
        CockpitPerformanceLog.startOnce()
        if let directory = diagnostics?.directory {
            startOnce(directory)
        }
        return diagnostics
    }

    private static func startOnce(_ diagnosticsDirectory: URL) {
        monitor.withLock { current in
            guard current == nil,
                  let created = try? MainThreadStallMonitor(
                      diagnosticsDirectory: diagnosticsDirectory, counters: { counters() }, context: { context() },
                  )
            else { return }
            created.start()
            current = created
        }
    }

    static func record(_ sidebar: SidebarScroll) {
        snapshot.withLock { $0.sidebar = sidebar }
    }

    static func record(_ counts: Counts) {
        snapshot.withLock { $0.counts = counts }
    }

    static func recordQuestions(_ count: Int) {
        snapshot.withLock { $0.questions = count }
    }

    /// Cumulative counters for the busy window; read off-main.
    static func counters() -> [String: Int] {
        var result = ["terminalBytes": TerminalFeedMeter.receivedBytes]
        let all = [
            rootBodies, workspaceBodies, sidebarBodies, sidebarRowBodies, questionRowBodies, canvasBodies,
            questionSlotRuns,
        ]
        for counter in all {
            result[counter.name] = counter.count
        }
        return result
    }

    /// Runs on the monitor's queue: no main-thread access, no titles, names or paths.
    static func context() -> [String: String] {
        var metadata: [String: String] = [:]
        let current = snapshot.withLock { $0 }
        if let sidebar = current.sidebar {
            metadata["sidebarContent"] = "\(sidebar.contentWidth)x\(sidebar.contentHeight)"
            metadata["sidebarClip"] = "\(sidebar.clipWidth)x\(sidebar.clipHeight)"
            metadata["sidebarOffsetY"] = String(sidebar.offsetY)
        }
        if let counts = current.counts {
            metadata["projects"] = String(counts.projects)
            metadata["tiles"] = String(counts.tiles)
            metadata["runningTiles"] = String(counts.runningTiles)
        }
        if let questions = current.questions {
            metadata["questions"] = String(questions)
        }
        // Global display coordinates, origin top left, the same space as the window bounds.
        if let pointer = CGEvent(source: nil)?.location {
            metadata["pointer"] = "\(whole(pointer.x)),\(whole(pointer.y))"
        }
        metadata["windows"] = windowBounds()
        // Updated by the main run loop: during a stall it shows the state when the stall began.
        metadata["appActive"] = String(NSRunningApplication.current.isActive)
        return metadata
    }

    /// Whole points; a non-finite layout value (an unbounded size) becomes -1 instead of trapping.
    static func whole(_ value: CGFloat) -> Int {
        value.isFinite ? Int(value.rounded()) : -1
    }

    /// Bounds of this process's on-screen windows; the window list never carries titles here.
    private static func windowBounds() -> String {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        let pid = ProcessInfo.processInfo.processIdentifier
        return list.compactMap { info -> String? in
            guard info[kCGWindowOwnerPID as String] as? Int32 == pid,
                  info[kCGWindowLayer as String] as? Int == 0,
                  let raw = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw)
            else { return nil }
            return "\(whole(bounds.minX)),\(whole(bounds.minY)) \(whole(bounds.width))x\(whole(bounds.height))"
        }.joined(separator: "; ")
    }
}

extension View {
    /// Feeds the sidebar scroll geometry to the stall log; it only writes when the rounded values change.
    func recordsSidebarScrollForStallDiagnostics() -> some View {
        onScrollGeometryChange(for: CockpitStallDiagnostics.SidebarScroll.self) { geometry in
            CockpitStallDiagnostics.SidebarScroll(
                contentWidth: CockpitStallDiagnostics.whole(geometry.contentSize.width),
                contentHeight: CockpitStallDiagnostics.whole(geometry.contentSize.height),
                clipWidth: CockpitStallDiagnostics.whole(geometry.containerSize.width),
                clipHeight: CockpitStallDiagnostics.whole(geometry.containerSize.height),
                offsetY: CockpitStallDiagnostics.whole(geometry.contentOffset.y),
            )
        } action: { _, sidebar in
            CockpitStallDiagnostics.record(sidebar)
        }
    }

    /// Keeps the stall log's project and tile counts current.
    func reportsStallDiagnostics(counts: CockpitStallDiagnostics.Counts) -> some View {
        onChange(of: counts, initial: true) { _, counts in
            CockpitStallDiagnostics.record(counts)
        }
    }
}
