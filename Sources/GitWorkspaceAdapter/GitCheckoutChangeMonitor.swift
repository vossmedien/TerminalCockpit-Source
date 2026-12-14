import CoreServices
import Foundation
import ProjectFeature

/// Feeds a `GitCheckoutChangeClock` from one FSEvents stream over its roots: file-level events, about a
/// second after the change, on a utility queue. The stream is replaced only when the set of roots changes;
/// the new one starts before the old one stops, so no change falls between them. Lives as long as the app.
public final class GitCheckoutChangeMonitor: @unchecked Sendable {
    private let clock: GitCheckoutChangeClock
    private let queue = DispatchQueue(label: "de.exampleorg.terminal-cockpit.checkout-changes", qos: .utility)
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private var roots: Set<String> = []

    public init(clock: GitCheckoutChangeClock) {
        self.clock = clock
    }

    deinit {
        if let stream {
            Self.end(stream)
        }
    }

    /// Watches exactly `requested`. False when FSEvents refused the stream: the clock then forgets every
    /// root, so callers read Git instead of trusting an unobserved checkout.
    @discardableResult
    public func watch(_ requested: Set<String>) -> Bool {
        lock.withLock {
            let wanted = clock.watch(requested)
            guard wanted != roots || (stream == nil && !wanted.isEmpty) else { return true }
            let previous = stream
            stream = nil
            roots = []
            defer {
                if let previous {
                    Self.end(previous)
                }
            }
            guard !wanted.isEmpty else { return true }
            guard let next = start(wanted) else {
                clock.reset()
                return false
            }
            stream = next
            roots = wanted
            return true
        }
    }

    private func start(_ paths: Set<String>) -> FSEventStreamRef? {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(clock).toOpaque(), retain: nil, release: nil,
            copyDescription: nil,
        )
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            { _, info, _, eventPaths, _, _ in
                guard let info else { return }
                let clock = Unmanaged<GitCheckoutChangeClock>.fromOpaque(info).takeUnretainedValue()
                // Unreadable paths: forget every root, so callers read Git until the next watch.
                guard let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String]
                else { return clock.reset() }
                clock.note(paths)
            },
            &context, Array(paths) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0, flags,
        ) else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            Self.end(stream)
            return nil
        }
        return stream
    }

    private static func end(_ stream: FSEventStreamRef) {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
