import CompanionFeature
import Foundation

/// How often the Mac reads the iPhone's command zone (TC#59, ADR 0022). At rest the question loop's
/// tick reads it, as before. Every second only while the phone's presence lease holds or a command was
/// read in the last `commandWindow`; a CloudKit refusal for load sends it back to the tick for at least
/// `refusalRest`, or as long as CloudKit asked.
@MainActor
final class CockpitCompanionReceivePacer {
    enum Pace: Equatable {
        case rest
        case fast
    }

    static let shared = CockpitCompanionReceivePacer()
    static let fastInterval: Duration = .seconds(1)
    static let commandWindow: TimeInterval = 120
    static let refusalRest: TimeInterval = 60

    private let clock: @MainActor () -> Date
    private let sleep: @MainActor (Duration) async -> Void
    private(set) var presentUntil: Date?
    private(set) var lastCommandAt: Date?
    private(set) var restUntil: Date?
    private var fastLoop: Task<Void, Never>?

    init(
        clock: @escaping @MainActor () -> Date = { Date() },
        sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) },
    ) {
        self.clock = clock
        self.sleep = sleep
    }

    /// The tick leaves the read to the fast loop while it runs, so reads never come closer than a second.
    var isRunningFast: Bool {
        fastLoop != nil
    }

    func pace(at now: Date) -> Pace {
        if let restUntil, now < restUntil {
            return .rest
        }
        let present = presentUntil.map { now < $0 } ?? false
        let recent = lastCommandAt.map { now.timeIntervalSince($0) < Self.commandWindow } ?? false
        return present || recent ? .fast : .rest
    }

    func note(_ report: CompanionReceiveReport, at now: Date) {
        presentUntil = report.presentUntil
        if report.admittedCommands > 0 {
            lastCommandAt = now
        }
        if let wait = report.refusedFor {
            restUntil = now.addingTimeInterval(max(wait, Self.refusalRest))
        }
    }

    /// Starts the one-second loop when the pace is fast and none runs. `receive` reads once and returns
    /// false when the companion can no longer read (off, pairing); the loop then ends.
    func keepPace(_ receive: @escaping @MainActor () async -> Bool) {
        guard fastLoop == nil, pace(at: clock()) == .fast else { return }
        fastLoop = Task { [weak self] in
            await self?.runFast(receive)
            // A stopped loop was already replaced; it must not clear its successor.
            if !Task.isCancelled {
                self?.fastLoop = nil
            }
        }
    }

    private func runFast(_ receive: @MainActor () async -> Bool) async {
        while pace(at: clock()) == .fast, !Task.isCancelled {
            await sleep(Self.fastInterval)
            guard pace(at: clock()) == .fast, !Task.isCancelled, await receive() else { return }
        }
    }

    func stop() {
        fastLoop?.cancel()
        fastLoop = nil
    }
}
