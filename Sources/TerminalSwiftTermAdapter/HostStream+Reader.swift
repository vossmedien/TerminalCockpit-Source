import Darwin
import TerminalHostProtocol

extension HostStream {
    enum Route {
        case none, pass(urgent: Bool), immediate
    }

    /// Read-queue state: decodes frames and coalesces each read's output into one delivery.
    /// Confined to `readQueue`.
    final class Reader: @unchecked Sendable {
        enum Event {
            case output([UInt8])
            /// A reattached session's recorded output; it bypasses `dataReceived` (TC#84).
            case replay([UInt8])
            case ended(Int32)
        }

        var decoder: HostFrameDecoder
        private var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        private var done = false

        init(decoder: HostFrameDecoder) {
            self.decoder = decoder
        }

        func read(from descriptor: Int32, _ emit: (Event) -> Void) {
            guard !done else { return }
            let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR || errno == EAGAIN {
                return
            }
            guard count > 0 else {
                done = true
                emit(.ended(HostStream.lostConnectionStatus))
                return
            }
            decoder.append(chunk[0 ..< count])
            drain(emit)
        }

        func drain(_ emit: (Event) -> Void) {
            var output = [UInt8]()
            while !done {
                let next: HostFrame?
                do {
                    next = try decoder.next()
                } catch {
                    // A corrupt stream ends like a lost connection.
                    done = true
                    break
                }
                guard let frame = next else { break }
                switch frame.kind {
                case .output:
                    output += frame.payload
                case .exit:
                    done = true
                    if !output.isEmpty {
                        emit(.output(output))
                    }
                    emit(.ended(frame.exitStatus ?? 0))
                    return
                case .control, .input, .resize:
                    continue
                }
            }
            if !output.isEmpty {
                emit(.output(output))
            }
            if done {
                emit(.ended(HostStream.lostConnectionStatus))
            }
        }
    }
}
