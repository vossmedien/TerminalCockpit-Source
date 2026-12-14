import Foundation

extension CockpitTerminalView {
    /// Preserves terminal coordinates across an inactive-surface resize without parsing each byte
    /// twice. A long hidden stream is caught up only once per bounded replay buffer.
    func prepareRendererForResize() {
        guard !rendererPendingOutput.isEmpty else { return }
        rendererNeedsFullReplay = true
        rendererPendingOutput = BoundedTerminalTrace(capacity: outputTrace.capacity)
    }

    func queueRendererOutput(_ bytes: ArraySlice<UInt8>) {
        guard !bytes.isEmpty, !rendererNeedsFullReplay else { return }
        if rendererPendingOutput.count + bytes.count > rendererPendingOutput.capacity {
            rendererNeedsFullReplay = true
            rendererPendingOutput = BoundedTerminalTrace(capacity: outputTrace.capacity)
            return
        }
        rendererPendingOutput.append(bytes)
    }
}
