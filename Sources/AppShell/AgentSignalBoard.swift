import CoreDomain
import Foundation

/// The tiles' agent signals (TC#80, ADR 0060): one port, fed by the provider adapters, read by the
/// question loop's screen pass. Nothing here knows a provider; a channel replaces only its own
/// entries. Not observable: only the loop reads it, so a report redraws nothing.
@MainActor
final class AgentSignalBoard: AgentSignalPort {
    static let shared = AgentSignalBoard()

    private(set) var signals: [SessionID: AgentSignal] = [:]

    func signal(for tile: SessionID) -> AgentSignal? {
        signals[tile]
    }

    /// A full pass of one channel: its tiles without a report lose their signal (a stopped tile, a
    /// hook that has not run in this process).
    func publish(_ next: [SessionID: AgentSignal], channel: AgentSignal.Channel) {
        signals = signals.filter { $0.value.channel != channel }.merging(next) { _, new in new }
    }

    /// One report as it arrives (a program status in the terminal stream).
    func report(_ signal: AgentSignal, for tile: SessionID) {
        signals[tile] = signal
    }

    /// A program status the tile's terminal read (`OSC 7501`, TC#80 E4b). `state=error` withdraws the
    /// signal: the error (a usage limit) is only on screen, so the fallback reads it after the new
    /// output. A status of another program or an unknown state says nothing.
    func receiveProgramStatus(_ payload: String, for tile: SessionID, at date: Date = Date()) {
        let fields = AgentSignal.programStatusFields(payload)
        guard fields["app"].map({ $0 == "codex" }) ?? true else { return }
        guard fields["state"] != "error" else {
            withdraw(tile, channel: .programStatus)
            return
        }
        guard let signal = AgentSignal.programStatus(payload, at: date) else { return }
        report(signal, for: tile)
    }

    /// Drops a tile's signal if `channel` reported it.
    func withdraw(_ tile: SessionID, channel: AgentSignal.Channel) {
        if signals[tile]?.channel == channel {
            signals[tile] = nil
        }
    }

    func retain(_ running: Set<SessionID>) {
        signals = signals.filter { running.contains($0.key) }
    }
}

/// Screen reads of the periodic pass, for the minute's performance line (TC#80; the line itself
/// belongs to E1). `periodic` counts reads under signal silence, `detail` reads of a blocked tile's
/// dialog; on-demand reads (a card, an action) are not counted.
@MainActor
final class AgentScreenReadMeter {
    enum Kind {
        case periodic
        case detail
    }

    private var periodicTimes: [Date] = []
    private var detailTimes: [Date] = []
    private(set) var periodicTotal = 0
    private(set) var detailTotal = 0

    func periodicPerMinute(now: Date = Date()) -> Int {
        periodicTimes.count { now.timeIntervalSince($0) < 60 }
    }

    func detailPerMinute(now: Date = Date()) -> Int {
        detailTimes.count { now.timeIntervalSince($0) < 60 }
    }

    func record(_ kind: Kind, now: Date = Date()) {
        switch kind {
        case .periodic:
            periodicTotal += 1
            periodicTimes = periodicTimes.filter { now.timeIntervalSince($0) < 60 } + [now]
        case .detail:
            detailTotal += 1
            detailTimes = detailTimes.filter { now.timeIntervalSince($0) < 60 } + [now]
        }
    }
}

/// The app's counters, readable by the performance log (E1) without knowing the question loop.
@MainActor
public enum AgentScreenReads {
    /// Periodic screen reads in the minute before `now`; 0 while every running tile has a live signal.
    public static func periodicPerMinute(now: Date = Date()) -> Int {
        CodexScreenActivity.shared.reads.periodicPerMinute(now: now)
    }

    /// Reads of blocked tiles' dialogs in the minute before `now` (signal-driven, not periodic).
    public static func detailPerMinute(now: Date = Date()) -> Int {
        CodexScreenActivity.shared.reads.detailPerMinute(now: now)
    }
}
