import Foundation
import SwiftTerm

/// The background emulator shares the existing PTY through its reply callback. It owns no
/// process. Queries arriving while its renderer is hidden still receive one timely answer.
///
/// Without a parse queue it is fed and read on the main actor, synchronously. With one
/// (ADR 0038, Stufe 5) every mutation runs on that serial queue and every read waits for the
/// bytes fed before it, so callers keep read-your-writes order; a read can therefore wait for a
/// backlog of that one session, at most what the main thread parsed itself before.
final class TerminalLiveSnapshot: TerminalDelegate, @unchecked Sendable {
    /// A reply, whether the bytes that caused it were fed with replies suppressed, and the
    /// launch generation they were fed under (a reply of a replaced launch is dropped).
    typealias Reply = @MainActor (ArraySlice<UInt8>, Bool, Int) -> Void

    private let reply: Reply
    private let queue: DispatchQueue?
    private lazy var terminal = Terminal(
        delegate: self,
        options: TerminalOptions(cols: 120, rows: 40, scrollback: 2000),
    )
    /// Confined like `terminal`: set around each feed.
    private var feedingSuppressed = false
    private var feedingGeneration = 0
    private var synchronizedOutput = SynchronizedOutputFilter()

    var parsesInBackground: Bool {
        queue != nil
    }

    /// Direct access for main-actor code and tests; nil while a parse queue owns the emulator.
    var mainActorTerminal: Terminal? {
        queue == nil ? terminal : nil
    }

    init(parsesInBackground: Bool = false, reply: @escaping Reply) {
        self.reply = reply
        queue = parsesInBackground
            ? DispatchQueue(label: "de.exampleorg.TerminalCockpit.terminal-parse", qos: .userInitiated)
            : nil
    }

    func feed(_ bytes: ArraySlice<UInt8>, suppressingReplies: Bool, generation: Int) {
        guard !bytes.isEmpty else { return }
        guard let queue else {
            parse(bytes, suppressingReplies: suppressingReplies, generation: generation)
            return
        }
        let copy = Array(bytes)
        queue.async {
            // SwiftTerm ends a synchronized-output block from a main-queue timer, which would
            // touch this queue's emulator. Nothing draws it, so it never enters that mode.
            let bytes = self.synchronizedOutput.removingBegin(from: copy)
            self.parse(bytes[...], suppressingReplies: suppressingReplies, generation: generation)
        }
    }

    /// Mutations other than output (size, reset, scrollback) keep their order with the bytes.
    func perform(_ body: @escaping @Sendable (Terminal) -> Void) {
        guard let queue else {
            body(terminal)
            return
        }
        queue.async { body(self.terminal) }
    }

    /// A new launch: empty screen and modes, nothing held back from the previous stream.
    func reset(scrollback: Int) {
        perform { [weak self] terminal in
            self?.synchronizedOutput = SynchronizedOutputFilter()
            terminal.resetToInitialState()
            terminal.changeScrollback(scrollback)
        }
    }

    func read<Value>(_ body: (Terminal) -> Value) -> Value {
        guard let queue else { return body(terminal) }
        return queue.sync { body(terminal) }
    }

    private func parse(_ bytes: ArraySlice<UInt8>, suppressingReplies: Bool, generation: Int) {
        guard !bytes.isEmpty else { return }
        feedingSuppressed = suppressingReplies
        feedingGeneration = generation
        terminal.feed(buffer: bytes)
        feedingSuppressed = false
    }

    func send(source _: Terminal, data: ArraySlice<UInt8>) {
        let suppressed = feedingSuppressed
        let generation = feedingGeneration
        guard queue != nil else {
            // Fed only by CockpitTerminalView on the main actor, synchronously. Capture the
            // immutable actor-bound callback without transferring the snapshot itself.
            MainActor.assumeIsolated { [reply] in reply(data, suppressed, generation) }
            return
        }
        let copy = Array(data)
        DispatchQueue.main.async { [reply] in
            MainActor.assumeIsolated { reply(copy[...], suppressed, generation) }
        }
    }
}

/// Keeps the headless emulator out of synchronized output: `CSI ? 2026 h` becomes `CSI ? 2026 l`
/// (same length, same parser boundary: its ESC still cancels an unfinished sequence), and a
/// combined list loses only that mode (`CSI ? 2026 ; 1004 h` becomes `CSI ? 1004 h`), as in
/// `TerminalRendererModeTrace`. Controls inside the list stay where they run. A possible start of
/// such a sequence at the end of one chunk is held back until the next.
struct SynchronizedOutputFilter {
    private static let escape: UInt8 = 0x1B
    private static let introducer = Array("\u{1B}[?".utf8)
    /// Longer lists pass unchanged instead of holding output back.
    private static let maximumLength = 64
    private var held: [UInt8] = []

    mutating func removingBegin(from chunk: [UInt8]) -> [UInt8] {
        let input = held + chunk
        held = []
        var output: [UInt8] = []
        output.reserveCapacity(input.count)
        var index = 0
        while index < input.count {
            guard input[index] == Self.escape else {
                output.append(input[index])
                index += 1
                continue
            }
            guard let end = Self.privateModeEnd(input, from: index) else {
                held = Array(input[index...])
                break
            }
            output += Self.withoutBegin(input[index ..< end])
            index = max(end, index + 1)
        }
        return output
    }

    /// The end of the `CSI ? <list>` at `start`: after its final byte, or where it stops being
    /// a plain mode list; nil when the chunk ends inside it.
    private static func privateModeEnd(_ input: [UInt8], from start: Int) -> Int? {
        for (offset, expected) in introducer.enumerated().dropFirst() {
            guard start + offset < input.count else { return nil }
            guard input[start + offset] == expected else { return start + 1 }
        }
        var index = start + introducer.count
        while index < input.count {
            switch input[index] {
            // Parameters, and what SwiftTerm runs (C0 with CAN) or ignores (DEL) inside them.
            case 0x30 ... 0x3B, 0x00 ... 0x18, 0x1C ... 0x1F, 0x7F:
                guard index - start < maximumLength else { return index }
                index += 1
            case UInt8(ascii: "h"): return index + 1
            default: return index
            }
        }
        return nil
    }

    private static func withoutBegin(_ sequence: ArraySlice<UInt8>) -> [UInt8] {
        guard sequence.last == UInt8(ascii: "h"), sequence.count > introducer.count else { return Array(sequence) }
        let tokens = sequence.dropFirst(introducer.count).dropLast()
            .split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false)
        let isBegin = { (token: ArraySlice<UInt8>) in
            token.filter { (0x20 ... 0x7E).contains($0) }.elementsEqual("2026".utf8)
        }
        guard tokens.contains(where: isBegin) else { return Array(sequence) }
        guard tokens.contains(where: { !isBegin($0) }) else { return Array(sequence.dropLast()) + [UInt8(ascii: "l")] }
        var output = introducer
        var first = true
        for token in tokens {
            guard !isBegin(token) else {
                output += token.filter { $0 < 0x20 || $0 == 0x7F } // the controls still run
                continue
            }
            if !first {
                output.append(UInt8(ascii: ";"))
            }
            first = false
            output += token
        }
        return output + [UInt8(ascii: "h")]
    }
}
