import AppKit
import Foundation

/// Bytes a tile handed its background parser and the parser has not consumed yet (TC#82).
/// Without a bound a hidden tile's main-thread share (record, queue for the renderer) is far
/// cheaper than its parse, so the parse queue would grow without limit and every screen read,
/// which waits for that queue, would wait for all of it.
final class TerminalParseBacklog: @unchecked Sendable {
    static let defaultLimit = 256 * 1024

    let limit: Int
    private let lock = NSLock()
    private var bytes = 0
    private let caughtUp: @Sendable () -> Void

    init(
        limit: Int = TerminalParseBacklog.defaultLimit,
        caughtUp: @escaping @Sendable () -> Void = { TerminalOutputScheduler.shared.requestPass(urgent: false) },
    ) {
        self.limit = limit
        self.caughtUp = caughtUp
    }

    var pending: Int {
        lock.withLock { bytes }
    }

    var isOverLimit: Bool {
        pending > limit
    }

    func add(_ count: Int) {
        lock.withLock { bytes += count }
    }

    /// Parse queue: the scheduler is woken once when the backlog falls back under the limit.
    func complete(_ count: Int) {
        let crossed: Bool = lock.withLock {
            let before = bytes
            bytes = max(0, bytes - count)
            return before > limit && bytes <= limit
        }
        if crossed {
            caughtUp()
        }
    }
}

/// The tile's side of the output scheduler: focus, parser backlog and the keystroke path.
extension CockpitTerminalView {
    /// The tile the user types into: first responder of the key window.
    var isOutputFocused: Bool {
        guard let window, window.isKeyWindow else { return false }
        return window.firstResponder === self
    }

    var outputPriority: TerminalOutputPriority {
        TerminalOutputPriority(isFocused: isOutputFocused, acceptsOutput: !parseBacklog.isOverLimit)
    }

    func connectOutputScheduler(_ stream: HostStream?) {
        stream?.priorityProvider = { [weak self] in self?.outputPriority ?? TerminalOutputPriority() }
    }

    /// Before output is fed: on the `LocalProcess` path nothing holds output back for a busy
    /// parser, so the main thread waits for it here, as long as it parsed itself before. The
    /// wait slows `LocalProcess`'s drain and its own back-pressure stops reading the PTY.
    func waitForParserIfBehind() {
        guard hostStream == nil, engine.parsesInBackground, parseBacklog.isOverLimit else { return }
        _ = headless.read { _ in 0 }
    }

    /// After output was fed: bytes that went to the parse queue count until it parsed them.
    func meterHeadlessParse(_ count: Int, queued: Bool) {
        guard queued, count > 0 else { return }
        parseBacklog.add(count)
        headless.perform { [parseBacklog] _ in parseBacklog.complete(count) }
    }
}
