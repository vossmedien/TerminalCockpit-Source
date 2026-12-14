import CoreDomain
import Foundation
import Observation

@MainActor
final class CockpitSessionRows {
    typealias Facts = CockpitSessionPresentationFacts

    /// The root's view state in the store's key; a change makes the rows read again.
    struct ViewState: Equatable {
        let windowID: UUID
        let goalRevision: Int
        let tiles: WorkspaceTileCollection
    }

    static let shared = CockpitSessionRows()
    static let floodWindow: Duration = .milliseconds(250)

    let window: Duration
    /// Waits for a pause in scrolling before a commit (ADR 0046); tests pass their own.
    let untilQuiet: @MainActor () async -> Void
    private var models: [SessionID: CockpitSessionRowModel] = [:]
    private var committed: Facts?
    private var pending: Facts?
    private var read: (@MainActor () -> Facts)?
    private weak var followedStore: CockpitSessionFactsStore?
    private var readRequested = false
    private var reading = false
    private var commitScheduled = false
    private var lastCommit: ContinuousClock.Instant?
    private var boundary: (at: Date, task: Task<Void, Never>)?
    private var viewState: ViewState?
    private(set) var commits = 0
    /// Rows that follow a store; an untracked input change wakes them all.
    private static let followers = NSHashTable<CockpitSessionRows>.weakObjects()

    /// Facts were submitted since launch; until then rows start empty.
    var hasFacts: Bool {
        pending != nil || committed != nil
    }

    var modelCount: Int {
        models.count
    }

    init(
        window: Duration = CockpitSessionRows.floodWindow,
        untilQuiet: @escaping @MainActor () async -> Void = { await CockpitInteractionQuiet.untilQuiet() },
    ) {
        self.window = window
        self.untilQuiet = untilQuiet
    }

    /// The row of `id`, made on first read from the newest facts; a later commit updates it in place.
    func row(_ id: SessionID) -> CockpitSessionRowModel {
        if let model = models[id] {
            return model
        }
        let model = CockpitSessionRowModel(id: id, facts: pending ?? committed)
        models[id] = model
        return model
    }

    /// Facts some reader computed; they reach the rows with the next commit.
    func submit(_ facts: Facts) {
        guard facts != (pending ?? committed) else { return }
        pending = facts
        scheduleCommit()
    }

    /// Reads the facts after every tracked change of `store`, after an untracked input changed and
    /// when `view` differs from the last one; `read` is the root's exact store read.
    func follow(
        _ store: CockpitSessionFactsStore, view: ViewState? = nil, read: @escaping @MainActor () -> Facts,
    ) {
        self.read = read
        if let view, view != viewState {
            viewState = view
            requestRead()
        }
        guard followedStore !== store else { return }
        followedStore = store
        Self.followers.add(self)
        observe(store)
    }

    /// `CockpitSessionFactsInputs` changed: the store's key differs, and nothing tracked says so.
    static func inputsChanged() {
        for rows in followers.allObjects {
            rows.requestRead()
        }
    }

    /// Applies `facts` to every row at once; rows whose values stay keep them. A row its session just
    /// left is cleared, which tells its readers, and given up: a reader asks for a new one.
    func commit(_ facts: Facts) {
        committed = facts
        if pending == facts {
            pending = nil
        }
        commits += 1
        for (id, model) in models where model.update(from: facts) && model.isEmpty {
            models[id] = nil
        }
    }

    private func observe(_ store: CockpitSessionFactsStore) {
        withObservationTracking {
            _ = store.revision
        } onChange: { [weak self, weak store] in
            Task { @MainActor in
                guard let self, let store, self.followedStore === store else { return }
                self.observe(store)
                self.requestRead()
            }
        }
    }

    func requestRead() {
        readRequested = true
        scheduleCommit()
    }

    private func scheduleCommit() {
        guard !commitScheduled, !reading else { return }
        commitScheduled = true
        let due = lastCommit.map { $0 + window }
        Task { @MainActor [weak self] in
            if let due, due > .now {
                try? await Task.sleep(until: due)
            }
            await self?.untilQuiet()
            self?.runCommit()
        }
    }

    private func runCommit() {
        commitScheduled = false
        lastCommit = .now
        if readRequested, let read {
            readRequested = false
            reading = true
            // The store's computation submits its result; a hit returns facts already submitted.
            submit(read())
            reading = false
        }
        if let pending {
            commit(pending)
        }
        scheduleBoundary()
        // A change during the read could not schedule a commit of its own.
        if readRequested {
            scheduleCommit()
        }
    }

    /// The facts' next window boundary: their value may flip there without any tracked change.
    private func scheduleBoundary() {
        guard read != nil, let until = followedStore?.validUntil else { return }
        if let boundary, boundary.at == until {
            return
        }
        boundary?.task.cancel()
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow) + 0.01))
            guard !Task.isCancelled, let self else { return }
            boundary = nil
            requestRead()
        }
        boundary = (until, task)
    }
}

extension [WorkspaceSession] {
    func session(_ id: SessionID) -> WorkspaceSession? {
        indices.first { self[$0].id == id }.map { self[$0] }
    }
}
