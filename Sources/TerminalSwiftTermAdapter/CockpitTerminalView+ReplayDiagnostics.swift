extension CockpitTerminalView {
    var diagnosticReplayByteCount: Int {
        outputTrace.count
    }

    var diagnosticReplayByteCapacity: Int {
        outputTrace.capacity
    }
}
