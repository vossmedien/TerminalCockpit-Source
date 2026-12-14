import Foundation

/// Incremental `TerminalRendererModeTrace` parser/accumulator maintained across `dataReceived` slices
/// so mode state (mouse, focus, kitty flags, alternate screen, partial UTF-8/escape `pending`) stays
/// intact when `outputTrace` is released during hosted renderer parking.
struct TerminalRendererModeTraceAccumulator {
    private static let maxModesBytes = 64 * 1024

    private var parser = TerminalTraceParser()
    private var recorder = TerminalRendererModeTrace.Recorder(
        maxModesBytes: maxModesBytes,
        resetClearsModes: true,
    )

    init() {}

    init(scanning bytes: [UInt8]) {
        for byte in bytes {
            parser.feed(byte, into: &recorder)
        }
    }

    var needsReplay: Bool {
        recorder.outsideCells || recorder.tabStops
    }

    var scan: TerminalRendererModeTrace.Scan {
        let pending = parser.pending
        return TerminalRendererModeTrace.Scan(
            modes: recorder.modes,
            pending: pending.isEmpty ? recorder.pendingCharacter : pending,
            needsReplay: needsReplay,
        )
    }

    mutating func append(_ slice: ArraySlice<UInt8>) {
        for byte in slice {
            parser.feed(byte, into: &recorder)
        }
    }
}
