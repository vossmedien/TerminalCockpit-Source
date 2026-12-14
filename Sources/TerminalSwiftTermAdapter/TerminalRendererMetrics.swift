import Foundation
import OSLog

/// A reveal in progress: when the tile was shown and how its renderer gets its screen back.
struct TerminalRendererReveal: Sendable {
    enum Path: String {
        /// The renderer stayed intact and had nothing to catch up.
        case intact
        /// The renderer stayed intact and parsed the output it missed while hidden.
        case caughtUp = "caught-up"
        /// A pooled or overflowed renderer copied the headless emulator's state.
        case hydrated
        /// A pooled or overflowed renderer parsed the recorded output again.
        case replayed
    }

    let startedAt: ContinuousClock.Instant
    var path: Path = .intact
}

/// Performance log points of the renderer pool (TC#83): reveal time until the first complete
/// frame, renderer rebuilds and parks. Read with
/// `log stream --predicate 'subsystem == "de.exampleorg.TerminalCockpit" && category == "Performance"'`.
@MainActor
enum TerminalRendererMetrics {
    nonisolated static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "Performance")
    /// Rebuilds of a renderer's screen from scratch since launch, over all tiles.
    private(set) static var rebuilds = 0
    private(set) static var parks = 0

    static func noteRebuild(_ path: TerminalRendererReveal.Path) {
        rebuilds += 1
        logger.notice("renderer-rebuild total=\(rebuilds, privacy: .public) path=\(path.rawValue, privacy: .public)")
    }

    static func notePark(hiddenFor: Duration?) {
        parks += 1
        let seconds = hiddenFor.map { Double($0.components.seconds) } ?? -1
        logger.notice("renderer-park total=\(parks, privacy: .public) hidden-s=\(seconds, privacy: .public)")
    }

    /// Called once the renderer holds the complete screen. The log line waits one main-queue
    /// turn, so the frame drawn from that screen is committed before the time is taken.
    static func noteRevealed(_ reveal: TerminalRendererReveal) {
        DispatchQueue.main.async {
            let elapsed = ContinuousClock.now - reveal.startedAt
            let milliseconds = Double(elapsed.components.seconds) * 1000
                + Double(elapsed.components.attoseconds) / 1e15
            logger.notice(
                """
                renderer-reveal ms=\(milliseconds, format: .fixed(precision: 1), privacy: .public) \
                path=\(reveal.path.rawValue, privacy: .public)
                """,
            )
        }
    }
}
