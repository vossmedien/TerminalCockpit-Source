import Foundation

/// What a tile's CLI itself reported about its turn, in fixed states (TC#80, ADR 0060). Provider
/// adapters feed it from structured channels (Claude's hooks, the OSC 7501 program status in the
/// terminal stream); the screen is read only where no such report speaks (`AgentScreenReadPolicy`).
public struct AgentSignal: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        /// Between a prompt and the end of the turn.
        case working
        /// The CLI stopped for the user: a permission, a question or another dialog.
        case blocked(BlockKind)
        /// Ready for the next prompt, without a finished turn to report.
        case waiting
        /// The turn ended; the CLI waits for the next prompt.
        case done
    }

    public enum BlockKind: String, Equatable, Sendable {
        case permission
        case question
        case other
    }

    /// Which structured channel reported; never the screen.
    public enum Channel: String, Equatable, Sendable {
        /// A CLI hook the Cockpit registered at launch (Claude, ADR 0050).
        case hook
        /// `OSC 7501` in the terminal output (Codex 0.169 sends it without configuration).
        case programStatus

        /// Whether a report that the CLI is ready (waiting, done) also says no dialog followed it.
        /// Codex draws its rate-limit model switch after `done` without `blocked` (probe #80, E4b
        /// review, 13.11.2026), so its ready screen is read after new output.
        public var vouchesForReadyScreen: Bool {
            self != .programStatus
        }
    }

    public let state: State
    /// When the channel last reported; its silence ages from here.
    public let reportedAt: Date
    public let channel: Channel

    public init(state: State, reportedAt: Date, channel: Channel) {
        self.state = state
        self.reportedAt = reportedAt
        self.channel = channel
    }

    public var isBlocked: Bool {
        if case .blocked = state {
            true
        } else {
            false
        }
    }

    /// The payload of one `ESC ] 7501 ; <payload> BEL`, as Codex writes it:
    /// `state=working:app=codex`, `state=blocked:app=codex:kind=permission`, `state=idle`, `state=done`.
    /// `state=error` and `state=clear` end a turn without a result; unknown states say nothing.
    /// Probed on Codex CLI 0.169.0, 13.11.2026 (#80).
    public static func programStatus(_ payload: String, at date: Date) -> Self? {
        let fields = programStatusFields(payload)
        let state: State? = switch fields["state"] {
        case "working": .working
        case "blocked": .blocked(BlockKind(rawValue: fields["kind"] ?? "") ?? .other)
        case "idle", "clear": .waiting
        case "done", "error": .done
        default: nil
        }
        return state.map { Self(state: $0, reportedAt: date, channel: .programStatus) }
    }

    /// The `key=value` fields of an `OSC 7501` payload (`state`, `app`, `kind`); the first of a
    /// repeated key counts.
    public static func programStatusFields(_ payload: String) -> [String: String] {
        Dictionary(
            payload.split(separator: ":").compactMap { field -> (String, String)? in
                let parts = field.split(separator: "=", maxSplits: 1)
                return parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
            },
            uniquingKeysWith: { first, _ in first },
        )
    }
}

/// A tile's current structured signal, if any channel of its CLI reported.
@MainActor
public protocol AgentSignalPort: AnyObject {
    func signal(for tile: SessionID) -> AgentSignal?
}

/// Signal before screen (TC#80): whether a periodic pass may read a tile's screen.
public enum AgentScreenReadPolicy {
    public enum Decision: Equatable, Sendable {
        /// A live signal speaks; the screen is not read.
        case signal
        /// A live signal says blocked: the dialog's text and choices are only on the screen, so it is
        /// read after new output. Also a ready report of a channel that does not vouch for its ready
        /// screen, once output followed it: a dialog without `blocked` reaches the question center.
        case detail
        /// No live signal (no channel, a failed hook, a silent channel): the screen fallback reads
        /// after new output.
        case fallback
    }

    /// New output this long after the last report without another report counts as silence (the
    /// channel may have failed mid-session). Orca uses the same two minutes for hook precedence.
    public static let silenceLimit: TimeInterval = 120

    /// `trustedSince`: reports before it (a hook a tile's CLI wrote before this app run, kept by a
    /// reattached PTY) cannot vouch for the screen the app first sees, which may show a dialog without
    /// a hook; such a tile is read like one without a signal until its channel reports again.
    public static func decide(
        signal: AgentSignal?, outputChangedAt: Date?, now: Date, trustedSince: Date? = nil,
    ) -> Decision {
        guard let signal, isLive(signal, outputChangedAt: outputChangedAt, now: now, trustedSince: trustedSince)
        else { return .fallback }
        if signal.isBlocked {
            return .detail
        }
        let ready = signal.state == .waiting || signal.state == .done
        guard ready, !signal.channel.vouchesForReadyScreen, let outputChangedAt, outputChangedAt > signal.reportedAt
        else { return .signal }
        return .detail
    }

    public static func isLive(
        _ signal: AgentSignal, outputChangedAt: Date?, now: Date, trustedSince: Date? = nil,
    ) -> Bool {
        if let trustedSince, signal.reportedAt < trustedSince {
            return false
        }
        guard let outputChangedAt, outputChangedAt > signal.reportedAt else { return true }
        return now.timeIntervalSince(signal.reportedAt) < silenceLimit
    }
}
