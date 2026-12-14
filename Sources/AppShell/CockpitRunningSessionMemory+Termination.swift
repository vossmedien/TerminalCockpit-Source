import Foundation
import OSLog

/// Answers AppKit's deferred quit exactly once: when the preparation finishes or when the deadline
/// passes, whichever comes first. What the preparation recorded until then is kept.
@MainActor
public final class CockpitTerminationGate {
    /// Upper bound for the whole preparation, not a fix for a slow step: a stuck goal read,
    /// coordinator cancel or server shutdown must never keep the app in its terminating state.
    /// `step` logs each duration so the slow step stays visible.
    public static let deadline: Duration = .seconds(15)
    private static let log = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "termination")

    private var reply: (@MainActor () -> Void)?
    private var preparation: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private let markTerminating: @MainActor () -> Void
    /// The deadline is a real upper bound in the app and a hand-driven one in tests; injecting it
    /// keeps the test independent of host scheduling instead of tuning a wall-clock budget.
    private let deadlineSleep: @MainActor (Duration) async throws -> Void
    public private(set) var hasBegun = false
    /// The reason the pending quit was answered with; the log line carries the same text.
    public private(set) var answeredReason: String?
    /// The step the preparation is in, so a passed deadline names the step that held it.
    private let progress = StepProgress()

    /// Reached by `step` through the preparation's task, so concurrent gates in tests stay apart.
    @TaskLocal private static var currentProgress: StepProgress?

    @MainActor private final class StepProgress {
        var running: String?
    }

    public init(
        markTerminating: @escaping @MainActor () -> Void = {
            CockpitRunningSessionMemory.isTerminating = true
        },
        deadlineSleep: @escaping @MainActor (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        },
    ) {
        self.markTerminating = markTerminating
        self.deadlineSleep = deadlineSleep
    }

    public func begin(
        deadline: Duration = deadline,
        prepare: @escaping @MainActor () async -> Void,
        reply: @escaping @MainActor () -> Void,
    ) {
        guard !hasBegun else { return }
        hasBegun = true
        self.reply = reply
        let progress = progress
        preparation = Task { @MainActor in
            await Self.$currentProgress.withValue(progress) { await prepare() }
            self.answer(reason: "prepared")
        }
        timeout = Task { @MainActor in
            do { try await deadlineSleep(deadline) } catch { return }
            let during = progress.running.map { " during \($0)" } ?? ""
            self.answer(reason: "deadline \(deadline)\(during)")
        }
    }

    /// A repeated quit while preparing means the user insists: the caller quits right away.
    /// The deadline stays armed, so the pending request is still answered if AppKit ignores that.
    public func abandon() {
        guard reply != nil else { return }
        Self.log.notice("termination preparation abandoned by a repeated quit")
        preparation?.cancel()
        markTerminating()
    }

    private func answer(reason: String) {
        guard let reply else { return }
        self.reply = nil
        cancelTasks()
        // A preparation cut short before this point must not let closing tiles count as user stops.
        markTerminating()
        answeredReason = reason
        Self.log.notice("termination answered: \(reason, privacy: .public)")
        reply()
    }

    private func cancelTasks() {
        preparation?.cancel()
        timeout?.cancel()
    }

    public static func step<T>(_ name: String, _ body: () async -> T) async -> T {
        let progress = currentProgress
        // Recorded before the step starts: a step that never returns writes no line of its own.
        let enclosing = progress?.running
        progress?.running = name
        let started = ContinuousClock.now
        let result = await body()
        progress?.running = enclosing
        let elapsed = String(describing: ContinuousClock.now - started)
        log.notice("termination step \(name, privacy: .public): \(elapsed, privacy: .public)")
        return result
    }
}
