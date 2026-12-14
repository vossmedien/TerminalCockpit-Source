import CockpitInboxFeature
import Foundation
import Observation
import ReleaseChannelFeature

/// A read-only observation of the checkout at the exact session path.
/// A nil branch with a verified HEAD means detached; both nil means unknown.
struct CockpitSessionBranchStatus: Sendable, Equatable {
    let branch: String?
    let head: String?
    let linkedWorktree: Bool?
    let observedAt: Date
}

@MainActor @Observable
final class CockpitSessionBranchController {
    typealias Reader = @Sendable (String) async throws -> CockpitSessionBranchStatus

    enum State: Equatable {
        case unknown
        case loading
        case observed(CockpitSessionBranchStatus)
        case unavailable
    }

    private struct Entry {
        let generation: UUID
        var state: State
    }

    private struct Pending {
        let generation: UUID
        let task: Task<Void, Never>
    }

    private var entries: [String: Entry] = [:]
    @ObservationIgnored private var pending: [String: Pending] = [:]
    @ObservationIgnored private var recency: [String] = []
    @ObservationIgnored private let read: Reader
    private static let cacheLimit = 256

    init(read: @escaping Reader) {
        self.read = read
    }

    func state(for path: String) -> State {
        entries[path]?.state ?? .unknown
    }

    /// Only entry or explicit user refresh starts a read; there is no polling.
    func load(path: String, refresh: Bool = false) async {
        guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let existing = pending[path] {
            touch(path)
            await existing.task.value
            return
        }
        if entries[path] != nil, !refresh {
            touch(path)
            return
        }
        guard reserve(path) else { return }
        let generation = UUID()
        entries[path] = Entry(generation: generation, state: .loading)
        let reader = read
        // A disappearing badge must not cancel another badge's shared read.
        let task = Task { @MainActor [weak self] in
            let state: State
            do {
                let observation = try await reader(path)
                state = .observed(observation)
            } catch {
                state = .unavailable
            }
            self?.finish(path: path, generation: generation, state: state)
        }
        pending[path] = Pending(generation: generation, task: task)
        await task.value
    }

    private func finish(path: String, generation: UUID, state: State) {
        guard entries[path]?.generation == generation,
              pending[path]?.generation == generation else { return }
        entries[path]?.state = state
        pending[path] = nil
    }

    private func reserve(_ path: String) -> Bool {
        if entries[path] == nil, entries.count >= Self.cacheLimit {
            // Active reads stay registered: eviction must never create a second flight.
            guard let oldest = recency.first(where: { pending[$0] == nil }) else { return false }
            entries[oldest] = nil
            recency.removeAll { $0 == oldest }
        }
        touch(path)
        return true
    }

    private func touch(_ path: String) {
        recency.removeAll { $0 == path }
        recency.append(path)
    }
}
