import Darwin
import Foundation

/// Drains diagnostics without retaining unbounded output from a long-lived child.
final class CodexManagedServerOutput: @unchecked Sendable {
    let pipe = Pipe()
    private let lock = NSLock()
    private var prefix = Data()
    private let maximumBytes = 8192

    func start() {
        DispatchQueue(label: "de.exampleorg.TerminalCockpit.managed-server-output", qos: .utility).async {
            let descriptor = self.pipe.fileHandleForReading.fileDescriptor
            var bytes = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = Darwin.read(descriptor, &bytes, bytes.count)
                if count < 0, errno == EINTR {
                    continue
                }
                guard count > 0 else { break }
                self.lock.withLock {
                    self.prefix.append(contentsOf: bytes.prefix(min(count, self.maximumBytes - self.prefix.count)))
                }
            }
            try? self.pipe.fileHandleForReading.close()
        }
    }

    func closeWriter() {
        try? pipe.fileHandleForWriting.close()
    }

    var captured: Data {
        lock.withLock { prefix }
    }
}
