import AppKit

extension CockpitTerminalView {
    /// Output a reattached process wrote before this view existed. Answers the emulator gives
    /// to the old terminal queries in it are dropped, as in the renderer replay.
    func feedRecordedOutput(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        isFeedingReplay = true
        dataReceived(slice: bytes[...])
        isFeedingReplay = false
    }
}
