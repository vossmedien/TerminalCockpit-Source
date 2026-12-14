import CloudKit
import CompanionAPI
import Foundation

/// When the phone writes its presence lease (`phonePresence.current` in `CompanionPhone`, TC#59, ADR
/// 0022): on coming to the front, when the user starts typing, then at most once a minute while the app
/// stays in front; `background` ends it at once. The lease grants nothing: it only lets the Mac read the
/// phone's commands every second and tells it that a receipt needs no notification.
enum CompanionPresencePlan {
    enum Event: Equatable {
        case foreground
        /// Focus in a text field, or typing in it.
        case composing
        /// The foreground loop's tick: renews a lease that is a minute old.
        case renew
        case background
    }

    struct Written: Equatable {
        let state: CompanionPhonePresence.State
        let sentAt: Date
    }

    static let renewal: TimeInterval = 60
    static let lease = CompanionPhonePresence.maximumLease

    /// What to write for an event, nil when nothing is due. A clock set back counts as due.
    static func presence(
        for event: Event, last: Written?, composing: Bool, now: Date,
    ) -> CompanionPhonePresence? {
        let active = last.map { $0.state != .background } ?? false
        let due = last.map { now.timeIntervalSince($0.sentAt) >= renewal || now < $0.sentAt } ?? true
        let state: CompanionPhonePresence.State
        switch event {
        case .foreground:
            guard !active || due else { return nil }
            state = composing ? .composing : .foreground
        case .composing:
            guard !active || last?.state != .composing || due else { return nil }
            state = .composing
        case .renew:
            // Nothing written yet means the first lease failed: the loop tries it again.
            guard last == nil || active, due else { return nil }
            state = composing ? .composing : .foreground
        case .background:
            guard active else { return nil }
            return CompanionPhonePresence(state: .background, sentAt: now, expiresAt: now)
        }
        return CompanionPhonePresence(state: state, sentAt: now, expiresAt: now.addingTimeInterval(lease))
    }
}

/// Writes the plan's leases one after another, so a `background` never overtakes the `foreground` it
/// ends. A refused write is tried again with the next event after a pause (CloudKit's Retry-After, at
/// least 15 s); `background` is always tried, since it ends the Mac's fast reading.
@MainActor
final class CompanionPresenceLease {
    typealias Write = @Sendable (CompanionEnvelope) async throws -> Void

    private let write: Write
    private(set) var last: CompanionPresencePlan.Written?
    private(set) var isComposing = false
    private var retryAfter = Date.distantPast
    private var tail: Task<Void, Never>?

    init(write: @escaping Write) {
        self.write = write
    }

    convenience init(transport: CompanionTransport) {
        self.init { try await transport.save([$0]) }
    }

    /// Returns once this event's write (if any) is done.
    func handle(_ event: CompanionPresencePlan.Event, now: @escaping @MainActor () -> Date = { Date() }) async {
        switch event {
        case .composing: isComposing = true
        case .background: isComposing = false
        case .foreground, .renew: break
        }
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            await perform(event, now: now())
        }
        tail = task
        await task.value
    }

    /// Focus left the text fields: the next renewal says `foreground` again.
    func endComposing() {
        isComposing = false
    }

    private func perform(_ event: CompanionPresencePlan.Event, now: Date) async {
        guard event == .background || now >= retryAfter,
              let presence = CompanionPresencePlan.presence(
                  for: event, last: last, composing: isComposing, now: now,
              ) else { return }
        // The ending gets a second try within the background time: without it the Mac reads every
        // second and holds back receipt notices until the lease runs out.
        for attempt in 0 ..< (event == .background ? 2 : 1) {
            do {
                if attempt > 0 {
                    try await Task.sleep(for: .seconds(1))
                }
                try await write(CompanionEnvelope.encode(presence, updatedAt: now))
                last = .init(state: presence.state, sentAt: presence.sentAt)
                retryAfter = .distantPast
                return
            } catch {
                retryAfter = now.addingTimeInterval(max(15, (error as? CKError)?.retryAfterSeconds ?? 0))
            }
        }
    }
}
