import Foundation
import Observation
import SessionFeature

/// Samples the terminal's attention-relevant viewport text at most once per interval.
/// Headers and status badges observe this value instead of every output chunk, so a busy
/// agent no longer re-renders its tile chrome dozens of times per second.
@MainActor
@Observable
final class TerminalAttentionSampler {
    static let defaultInterval: Duration = .seconds(1)

    private(set) var snapshot = SessionTerminalAttentionSnapshot(outputSequence: 0, text: "")
    @ObservationIgnored private weak var lifecycle: TerminalLifecycleController?
    @ObservationIgnored private let interval: Duration
    @ObservationIgnored private var sampledSequence: Int?
    @ObservationIgnored private var observers = Set<UUID>()
    @ObservationIgnored private var isArmed = false
    @ObservationIgnored private var changedDuringCooldown = false
    /// One-shot (at most `interval`) coalescing window after a sample; no periodic loop exists.
    @ObservationIgnored private var cooldown: Task<Void, Never>?

    init(lifecycle: TerminalLifecycleController, interval: Duration = defaultInterval) {
        self.lifecycle = lifecycle
        self.interval = interval
    }

    func beginObserving(_ token: UUID) {
        guard observers.insert(token).inserted else { return }
        sample()
        arm()
    }

    func endObserving(_ token: UUID) {
        observers.remove(token)
        guard observers.isEmpty else { return }
        cooldown?.cancel()
        cooldown = nil
        changedDuringCooldown = false
    }

    isolated deinit {
        cooldown?.cancel()
    }

    /// Event trigger: wakes only when the lifecycle's observable `outputSequence` changes.
    private func arm() {
        guard !isArmed, let lifecycle else { return }
        isArmed = true
        withObservationTracking {
            _ = lifecycle.outputSequence
        } onChange: { [weak self] in
            // `onChange` runs before the value is stored; hop to read the new sequence.
            Task { @MainActor in self?.outputDidChange() }
        }
    }

    private func outputDidChange() {
        isArmed = false
        guard !observers.isEmpty else { return }
        guard cooldown == nil else {
            changedDuringCooldown = true
            return
        }
        sampleAndCoolDown()
    }

    private func sampleAndCoolDown() {
        sample()
        arm()
        cooldown = Task { [weak self, interval] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled, let self else { return }
            cooldown = nil
            guard changedDuringCooldown else { return }
            changedDuringCooldown = false
            sampleAndCoolDown()
        }
    }

    /// Takes a sample immediately, e.g. when a caller must react to the latest output.
    /// Only prompts the Cockpit reacts to are published; ordinary output of a busy agent keeps
    /// the snapshot unchanged, so tile chrome is not recomputed every second.
    func sample() {
        guard !observers.isEmpty else { return }
        guard let lifecycle else { return }
        let sequence = lifecycle.outputSequence
        guard sequence != sampledSequence else { return }
        sampledSequence = sequence
        let text = TerminalAccessibilitySnapshot.attentionText(from: lifecycle.currentViewportText)
        let relevant = Self.mayContainPrompt(text) ? text : ""
        if relevant != snapshot.text {
            snapshot = SessionTerminalAttentionSnapshot(outputSequence: sequence, text: relevant)
        }
    }

    /// Cheap prefilter for the trust and goal-resume prompts the status resolvers classify.
    static func mayContainPrompt(_ text: String) -> Bool {
        text.contains("Resume paused goal?") || text.range(of: "trust", options: .caseInsensitive) != nil
    }
}
