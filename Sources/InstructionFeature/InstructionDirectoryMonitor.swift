import Darwin
import Foundation

public final class InstructionDirectoryMonitor: @unchecked Sendable {
    private let paths: [String]
    private let queue: DispatchQueue
    private let debounce: Duration
    private let lock = NSLock()
    private var sources: [DispatchSourceFileSystemObject] = []
    private var continuation: AsyncStream<Void>.Continuation?
    private var pendingEmission: DispatchWorkItem?

    public init(
        paths: [String],
        debounce: Duration = .milliseconds(120),
    ) {
        self.paths = Array(Set(paths)).sorted()
        self.debounce = debounce
        queue = DispatchQueue(label: "de.exampleorg.terminal-cockpit.instructions", qos: .utility)
    }

    deinit {
        cancel()
    }

    public func events() -> AsyncStream<Void> {
        AsyncStream { [weak self] continuation in
            guard let self else {
                continuation.finish()
                return
            }
            install(continuation)
            continuation.onTermination = { [weak self] _ in self?.cancel() }
        }
    }

    public func cancel() {
        let current: ([DispatchSourceFileSystemObject], AsyncStream<Void>.Continuation?) = lock.withLock {
            pendingEmission?.cancel()
            pendingEmission = nil
            let result = (sources, continuation)
            continuation = nil
            sources.removeAll()
            return result
        }
        current.1?.finish()
        current.0.forEach { $0.cancel() }
    }
}

private extension InstructionDirectoryMonitor {
    func install(_ streamContinuation: AsyncStream<Void>.Continuation) {
        let newSources: [DispatchSourceFileSystemObject] = paths.compactMap { path in
            let descriptor = open(path, O_EVTONLY)
            guard descriptor >= 0 else { return nil }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor,
                eventMask: [.write, .delete, .rename, .extend, .attrib, .link, .revoke],
                queue: queue,
            )
            source.setEventHandler { [weak self] in self?.scheduleEmission() }
            source.setCancelHandler { close(descriptor) }
            return source
        }
        let previous: ([DispatchSourceFileSystemObject], AsyncStream<Void>.Continuation?) = lock.withLock {
            let result = (sources, continuation)
            continuation = streamContinuation
            sources = newSources
            return result
        }
        previous.1?.finish()
        previous.0.forEach { $0.cancel() }
        newSources.forEach { $0.resume() }
    }

    func scheduleEmission() {
        lock.withLock {
            pendingEmission?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.lock.withLock {
                    self?.pendingEmission = nil
                    self?.continuation?.yield()
                }
            }
            pendingEmission = work
            queue.asyncAfter(deadline: .now() + debounce.timeInterval, execute: work)
        }
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let components = components
        return TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18
    }
}
