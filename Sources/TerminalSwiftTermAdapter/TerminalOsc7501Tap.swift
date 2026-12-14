import Foundation

/// Taps `OSC 7501` (program status) for the tile's signal port (TC#80, ADR 0060). Every live byte is
/// parsed by exactly one emulator: the headless one, or a live renderer while single-emulator mode
/// leaves the parsing to it; each reports only while it is that emulator. Output fed again (renderer
/// replay, a lagging headless emulator catching up, a reattached host's recorded output) reports
/// nothing: its states were reported when written, or are older than this view.
final class TerminalOsc7501Tap: @unchecked Sendable {
    static let code = 7501

    /// Whether the bytes fed to the headless emulator next are live, under which launch, and how many
    /// renderer reports the main actor had delivered when they were fed (`rendererEpoch`).
    struct FeedMark: Equatable {
        var live: Bool
        var generation: Int
        var epoch = 0
    }

    /// Main actor only: the receiver of reports, and the mark last sent to the parse context.
    var handler: (@MainActor (String) -> Void)?
    var sentMark: FeedMark?
    /// Main actor only: renderer reports delivered so far. The renderer reports as the bytes arrive,
    /// the headless emulator after its parse queue; a headless report of bytes fed before a renderer
    /// report is older than it and is dropped, so a late `working` cannot follow a newer `done`.
    private(set) var rendererEpoch = 0
    private let deliver: @MainActor (String, Int) -> Void
    /// Parse context only (the headless parse queue, or the main actor without one).
    private var parseMark = FeedMark(live: false, generation: -1)

    /// `deliver` gets a payload and the launch generation it was parsed under.
    init(deliver: @escaping @MainActor (String, Int) -> Void) {
        self.deliver = deliver
    }

    /// Runs in the parse context, in feed order.
    func setParseMark(_ mark: FeedMark) {
        parseMark = mark
    }

    /// The headless emulator's handler; runs in its parse context.
    func headlessReceived(_ data: ArraySlice<UInt8>) {
        let mark = parseMark
        guard mark.live, let payload = Self.payload(data) else { return }
        guard !Thread.isMainThread else {
            MainActor.assumeIsolated { deliverHeadless(payload, mark) }
            return
        }
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated { deliverHeadless(payload, mark) }
        }
    }

    /// A report of the renderer while it parses the live output; newer than every byte fed before.
    @MainActor
    func rendererReceived(_ payload: String) {
        rendererEpoch += 1
        handler?(payload)
    }

    @MainActor
    private func deliverHeadless(_ payload: String, _ mark: FeedMark) {
        guard mark.epoch == rendererEpoch else { return }
        deliver(payload, mark.generation)
    }

    /// The text after `7501;`; nil for an empty one, one that is not UTF-8, or a query (`?`), which
    /// nothing answers.
    static func payload(_ data: ArraySlice<UInt8>) -> String? {
        guard let payload = String(bytes: data, encoding: .utf8), !payload.isEmpty, payload != "?" else { return nil }
        return payload
    }
}
