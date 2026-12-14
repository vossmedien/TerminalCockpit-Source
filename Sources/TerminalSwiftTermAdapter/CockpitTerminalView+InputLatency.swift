import AppKit
import OSLog

/// Input latency of the focused terminal (ADR 0043, AC-B1/AC-F3): from the key event's own
/// timestamp to the first frame handed to Metal after output arrived for it. One log line per
/// measured key, without key, text, session or path; `Scripts/perf-responsiveness.py` reads them.
/// Ceiling: the end point is the frame's encode, not its display (~one refresh later), and output
/// of a busy tile counts as the echo. Keys without output expire after one second unmeasured.
struct TerminalInputLatencyProbe {
    static let expiry: TimeInterval = 1
    private var keyAt: TimeInterval?
    private var outputSeen = false

    /// A key typed while one is pending joins it: the older key is the slower one.
    mutating func key(at uptime: TimeInterval) {
        if let keyAt, uptime - keyAt < Self.expiry {
            return
        }
        keyAt = uptime
        outputSeen = false
    }

    mutating func output() {
        if keyAt != nil {
            outputSeen = true
        }
    }

    /// Milliseconds from the pending key to this frame, once output followed the key.
    mutating func frame(at uptime: TimeInterval) -> Double? {
        guard let keyAt else { return nil }
        guard uptime - keyAt < Self.expiry else {
            self.keyAt = nil
            return nil
        }
        guard outputSeen else { return nil }
        self.keyAt = nil
        return (uptime - keyAt) * 1000
    }
}

extension CockpitTerminalView {
    /// Only keys that echo: printable characters, Return and Backspace without Command or Control.
    /// A silent key (shortcut, arrow at a line end) would otherwise hold the measurement open.
    func noteInputLatencyKey(_ event: NSEvent) {
        guard isRendererActive, event.modifierFlags.isDisjoint(with: [.command, .control]) else { return }
        // Arrow and function keys arrive as private-use characters, shortcuts as control ones.
        let silent: Set<Unicode.GeneralCategory> = [.control, .privateUse, .format]
        let printable = event.characters?.unicodeScalars.contains { !silent.contains($0.properties.generalCategory) }
        guard [36, 51, 76].contains(event.keyCode) || printable == true else { return }
        metalFramePacer?.inputLatency.key(at: event.timestamp)
    }
}

extension TerminalMetalFramePacer {
    static let performanceLogger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "Performance")

    func noteFrameForInputLatency() {
        guard let milliseconds = inputLatency.frame(at: ProcessInfo.processInfo.systemUptime) else { return }
        Self.performanceLogger.notice(
            "input-latency ms=\(milliseconds, format: .fixed(precision: 1), privacy: .public)",
        )
    }
}
