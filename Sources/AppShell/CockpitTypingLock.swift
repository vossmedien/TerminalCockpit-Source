import CoreDomain
import Foundation

/// One Cockpit input at a time per tile. Goal, message, queued brief and answer used to be typed by
/// parallel tasks: the second paste landed behind the first before Claude echoed it, and both were
/// sent as one "/goal …" line. Whoever holds the lock pastes and confirms; the others wait, but
/// never without a bound: a holder's confirmation can take minutes.
@MainActor
enum CockpitTypingLock {
    /// How long a caller without its own deadline waits for the lock.
    nonisolated static let defaultWait: TimeInterval = 10 * 60

    private struct Waiter {
        let id: UUID
        let resume: CheckedContinuation<Bool, Never>
    }

    private static var held = Set<SessionID>()
    private static var waiting: [SessionID: [Waiter]] = [:]

    /// Stop queued writers immediately; the current holder retains its lock until it exits.
    static func cancelPending() {
        let queues = waiting
        waiting.removeAll()
        for waiter in queues.values.flatMap(\.self) {
            waiter.resume.resume(returning: false)
        }
    }

    /// A stopped session or project: its queued writers end now, other tiles keep waiting.
    static func cancelPending(for sessions: Set<SessionID>) {
        for sessionID in sessions {
            let queue = waiting.removeValue(forKey: sessionID) ?? []
            for waiter in queue {
                waiter.resume.resume(returning: false)
            }
        }
    }

    static func isHeld(_ sessionID: SessionID) -> Bool {
        held.contains(sessionID)
    }

    /// Runs `body` holding the tile's lock; waits for it until `deadline` and then throws
    /// `CockpitTypingBusy`. A deadline in the past fails at once when the lock is held.
    static func run<T>(
        _ sessionID: SessionID, until deadline: Date = Date().addingTimeInterval(defaultWait),
        _ body: () async throws -> T,
    ) async throws -> T {
        try await runLocked(sessionID, until: deadline, policy: .shared, scopeCheck: {
            try CockpitScopeStopLatch.shared.requireAllowed(session: sessionID)
        }, body)
    }

    /// A clicked stopped tile needs the same exclusive slot before releasing its own latch.
    /// Project/global stops and an unreadable latch still refuse the restore.
    static func tryRunForExplicitRestore<T>(
        _ sessionID: SessionID, project: ProjectID,
        policy: CockpitGlobalStopPolicy = .shared, latch: CockpitScopeStopLatch = .shared,
        _ body: () async throws -> T,
    ) async throws -> T {
        try await runLocked(sessionID, until: .distantPast, policy: policy, scopeCheck: {
            try latch.requireAllowed(session: nil, project: project)
        }, body)
    }

    private static func runLocked<T>(
        _ sessionID: SessionID, until deadline: Date, policy: CockpitGlobalStopPolicy,
        scopeCheck: () throws -> Void, _ body: () async throws -> T,
    ) async throws -> T {
        let permit = try policy.requireWorkAllowed()
        try scopeCheck()
        if held.contains(sessionID) {
            guard deadline > Date(), await acquire(sessionID, until: deadline) else { throw CockpitTypingBusy() }
        } else {
            held.insert(sessionID)
        }
        defer { handOn(sessionID) }
        try Task.checkCancellation()
        try policy.requireWorkAllowed(permit)
        try scopeCheck()
        return try await body()
    }

    /// Fails at once when another input holds the tile.
    static func tryRun<T>(_ sessionID: SessionID, _ body: () async throws -> T) async throws -> T {
        try await run(sessionID, until: .distantPast, body)
    }

    /// Closing a finished tile types nothing: the lock still keeps a writer out and the global stop refuses,
    /// but a stopped session or project is the state the finished-worker rules close (decision 27.10.2026).
    static func tryRunToClose<T>(_ sessionID: SessionID, _ body: () async throws -> T) async throws -> T {
        try await runLocked(sessionID, until: .distantPast, policy: .shared, scopeCheck: {}, body)
    }

    private static func acquire(_ sessionID: SessionID, until deadline: Date) async -> Bool {
        let id = UUID()
        return await withCheckedContinuation { continuation in
            waiting[sessionID, default: []].append(Waiter(id: id, resume: continuation))
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                guard let index = waiting[sessionID]?.firstIndex(where: { $0.id == id }) else { return }
                let waiter = waiting[sessionID]?.remove(at: index)
                waiter?.resume.resume(returning: false)
            }
        }
    }

    /// The next waiter takes the lock as it is; without one it is free.
    private static func handOn(_ sessionID: SessionID) {
        if var queue = waiting[sessionID], !queue.isEmpty {
            let next = queue.removeFirst()
            waiting[sessionID] = queue.isEmpty ? nil : queue
            next.resume.resume(returning: true)
        } else {
            held.remove(sessionID)
            waiting[sessionID] = nil
        }
    }
}

/// Another Cockpit input is being typed into the tile; wait or try again later.
struct CockpitTypingBusy: LocalizedError {
    var errorDescription: String? {
        String(localized: "In die Session wird gerade eine andere Eingabe getippt.", bundle: .main)
    }
}
