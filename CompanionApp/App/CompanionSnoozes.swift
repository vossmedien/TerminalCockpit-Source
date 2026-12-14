import CompanionAPI
import Foundation

/// Questions the user put off on this device, hidden from "Jetzt" for half an hour.
enum CompanionSnoozes {
    static let interval: TimeInterval = 30 * 60
    static let key = "companion.snoozed-questions"

    static func snooze(_ questionID: String, now: Date = Date(), for duration: TimeInterval = interval) {
        var all = current(now: now)
        all[questionID] = now.addingTimeInterval(duration)
        UserDefaults.standard.set(all.mapValues(\.timeIntervalSince1970), forKey: key)
    }

    static let doneKey = "companion.done-questions"

    /// "Erledigt": this instance of the question (its `askedAt`) leaves this iPhone; asked again,
    /// it shows again. The mark goes when the Mac closes the question.
    static func markDone(_ question: CompanionQuestion) {
        var done = doneMarks()
        done[question.questionID] = question.askedAt.timeIntervalSince1970
        UserDefaults.standard.set(done, forKey: doneKey)
        Task { await CompanionSync.removeNotifications(forQuestion: question.questionID) }
    }

    static func isDone(_ question: CompanionQuestion) -> Bool {
        doneMarks()[question.questionID] == question.askedAt.timeIntervalSince1970
    }

    private static func doneMarks() -> [String: Double] {
        UserDefaults.standard.dictionary(forKey: doneKey) as? [String: Double] ?? [:]
    }

    /// A question gone this long was closed on the Mac; one missed read there removes it for a tick.
    static let closedAfter: TimeInterval = 15
    @MainActor private static var goneSince: [String: Date] = [:]

    /// A question the Mac closed takes its snooze along: the same dialog later is a new one.
    @MainActor
    static func forget(except open: Set<String>, now: Date = Date()) {
        let done = doneMarks()
        if done.keys.contains(where: { !open.contains($0) }) {
            UserDefaults.standard.set(done.filter { open.contains($0.key) }, forKey: doneKey)
        }
        let snoozed = current(now: now)
        goneSince = goneSince.filter { snoozed[$0.key] != nil && !open.contains($0.key) }
        for id in snoozed.keys where !open.contains(id) && goneSince[id] == nil {
            goneSince[id] = now
        }
        let closed = goneSince.filter { now.timeIntervalSince($0.value) >= closedAfter }.keys
        guard !closed.isEmpty else { return }
        UserDefaults.standard.set(
            snoozed.filter { !closed.contains($0.key) }.mapValues(\.timeIntervalSince1970), forKey: key,
        )
        closed.forEach { goneSince[$0] = nil }
    }

    /// Both stores, read once for a whole list.
    struct Hidden {
        let snoozed: [String: Date]
        let done: [String: Double]

        func hides(_ question: CompanionQuestion) -> Bool {
            snoozed[question.questionID] != nil || done[question.questionID] == question.askedAt.timeIntervalSince1970
        }
    }

    static func hidden(now: Date = Date()) -> Hidden {
        Hidden(snoozed: current(now: now), done: doneMarks())
    }

    static func isSnoozed(_ questionID: String, now: Date = Date()) -> Bool {
        current(now: now)[questionID] != nil
    }

    /// Existing local marks survive a globally quiet inbox event only for the exact native question.
    static func questionIDs(matchingFingerprints fingerprints: Set<String>) -> Set<String> {
        let identifiers = Set(doneMarks().keys).union(current(now: Date()).keys)
        return Set(identifiers.filter { fingerprints.contains(CompanionQuestion.stableID(for: $0)) })
    }

    private static func current(now: Date) -> [String: Date] {
        let stored = UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
        return stored.mapValues(Date.init(timeIntervalSince1970:)).filter { $0.value > now }
    }
}
