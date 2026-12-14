import CoreDomain
import Foundation

/// What a pending Claude continuation may do on this tick.
enum ClaudeContinuationHold: Equatable, Sendable {
    case go
    /// Held work: the text says, on the tile, what the continuation waits for.
    case wait(String)
    /// STOP, a closed tile or a tile now bound to another account: this continuation is no one's.
    case drop
}

/// The one way a Claude continuation (a cut-off turn after a restart or a rolled-back switch, an
/// interrupted goal) reaches its tile. Every tick asks `hold` again, right before sending too, so a
/// rollback onto an account at its reserve or a stop in between sends nothing until it is free.
@MainActor
struct ClaudeContinuationDelivery {
    enum Outcome: Equatable {
        case sent
        case dropped
        /// Held past `holdTicks`: the continuation ends with a notice instead of going on days later.
        case expired
    }

    /// Readiness checks, one per second, before the continuation is sent anyway.
    var readinessTicks = 180
    /// Checks while held, `holdInterval` apart: 24 h, as for any waiting input (ADR 0052).
    var holdTicks = 8640
    var holdInterval: Duration = .seconds(10)
    var sleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    let hold: @MainActor () -> ClaudeContinuationHold
    /// Claude's input is ready since the given moment (status line drawn after it, or its prompt
    /// on screen): the request, or the release of a hold, after which readiness counts anew.
    var ready: @MainActor (Date) async -> Bool
    /// After the readiness wait: still running and no trust question open.
    var mayFallBack: @MainActor () -> Bool
    /// The wait reason shown on the tile, given with the one shown before; nil clears it, but only
    /// while the tile still shows this run's notice (a successor may have set its own).
    let showWait: @MainActor (_ previous: String?, _ reason: String?) -> Void
    var send: @MainActor () async -> Void

    /// The state of one run: readiness ticks, held ticks and the notice on the tile.
    private final class Progress {
        var readiness = 0
        var held = 0
        var since = Date()
        var shown: String?
    }

    func run() async -> Outcome {
        let progress = Progress()
        // Abfrageschleife: Claude's readiness has no event of its own, and a reserve or scope stop is
        // released elsewhere; bounded by `readinessTicks` seconds plus `holdTicks` held checks.
        while !Task.isCancelled {
            await sleep(progress.shown == nil ? .seconds(1) : holdInterval)
            // A replaced run wakes at once and must not set its notice over its successor's.
            guard !Task.isCancelled else { break }
            if let outcome = settleHold(progress) {
                return outcome
            }
            guard progress.shown == nil else { continue }
            if progress.readiness < readinessTicks {
                progress.readiness += 1
                guard await ready(progress.since) else { continue }
            } else if !mayFallBack() {
                return .dropped
            }
            // `ready` suspended: whatever changed meanwhile decides before the text goes out, and a
            // successor that replaced this run meanwhile sends instead of it.
            guard !Task.isCancelled else { break }
            guard hold() == .go else { continue }
            await send()
            return .sent
        }
        show(nil, progress)
        return .dropped
    }

    /// Applies this tick's hold: an outcome ends the run, a wait leaves its notice on the tile.
    private func settleHold(_ progress: Progress) -> Outcome? {
        switch hold() {
        case .drop:
            show(nil, progress)
            return .dropped
        case let .wait(reason):
            show(reason, progress)
            progress.held += 1
            guard progress.held < holdTicks else {
                show(nil, progress)
                return .expired
            }
        case .go:
            if progress.shown != nil {
                // Hours may have passed: the old readiness and status line say nothing any more.
                progress.readiness = 0
                progress.since = Date()
            }
            show(nil, progress)
        }
        return nil
    }

    private func show(_ reason: String?, _ progress: Progress) {
        guard reason != progress.shown else { return }
        let previous = progress.shown
        progress.shown = reason
        showWait(previous, reason)
    }
}
