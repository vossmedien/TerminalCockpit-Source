import AppKit
import TerminalHostProtocol

extension CockpitTerminalView {
    var isProcessRunning: Bool {
        hostStream?.isRunning ?? process.running
    }

    /// Programmatic and headless replies take the same way as typed input.
    func writeToProcess(_ bytes: ArraySlice<UInt8>) {
        if let hostStream {
            hostStream.send(bytes)
        } else if !holds(.bytes(Array(bytes))) {
            process.send(data: bytes)
        }
    }

    /// Subscribes to a host session directly. Output feeds the view like `LocalProcess` output.
    func attachHostStream(
        paths: HostPaths, key: String, offset: UInt64, timeout: TimeInterval,
        exit: @escaping @MainActor (Int32) -> Void,
    ) throws {
        let size = (terminal.cols, terminal.rows)
        hostStream = try HostStream(
            paths: paths, key: key, offset: offset, size: size, timeout: timeout,
            output: { [weak self] bytes in self?.dataReceived(slice: bytes[...]) },
            exit: { status in exit(status) },
        )
        hostStreamSize = size
    }

    override func setFrameSize(_ newSize: NSSize) {
        flushHeadlessBeforeResize()
        super.setFrameSize(newSize)
        forwardHostStreamSize()
    }

    /// `LocalProcessTerminalView` sizes only its own PTY; a stream sends the size as a frame.
    func forwardHostStreamSize() {
        guard let hostStream, hostStream.isRunning, let terminal else { return }
        let size = (columns: terminal.cols, rows: terminal.rows)
        guard hostStreamSize.map({ $0 != size }) ?? true else { return }
        hostStreamSize = size
        hostStream.resize(columns: size.columns, rows: size.rows)
        processDelegate?.sizeChanged(source: self, newCols: size.columns, newRows: size.rows)
    }
}
