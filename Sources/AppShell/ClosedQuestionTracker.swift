import Foundation

/// When a question has really closed: gone from every read for `closedAfter`. A screen read that
/// misses a dialog once does not count, so its answered mark and its notification stay. A question
/// the user still owes an answer (`isOwed`) does not close when its session goes on: it stays on the
/// desk until it is answered, the user writes to the session, the session asks again or it ends.
struct ClosedQuestionTracker {
    static let closedAfter: TimeInterval = 15
    private var seen: [String: CockpitQuestion] = [:]
    private var goneSince: [String: Date] = [:]
    /// Gone from the reads and still owed, by ID.
    private var outlived: [String: CockpitQuestion] = [:]
    /// Owed questions taken back from the Inbox after a restart, until when their session may still be
    /// starting (`restore`).
    private var restoredUntil: [String: Date] = [:]
    /// The Inbox was read for owed questions once in this run of the Cockpit.
    private(set) var didRestore = false

    /// A question seen and not closed yet, also while it is gone from the reads.
    func question(id: String) -> CockpitQuestion? {
        seen[id]
    }

    /// Every question not closed yet: read now, owed, or gone and running out its time.
    var tracked: [CockpitQuestion] {
        Array(seen.values)
    }

    /// Questions no session shows any more that the user still owes an answer, in a stable order.
    var owed: [CockpitQuestion] {
        outlived.values.sorted { $0.id < $1.id }
    }

    /// The questions that closed with this read; each is reported once. A question gone from the read
    /// that is still `owed` neither closes nor runs out its time: once it is owed no longer, it closes
    /// `closedAfter` later like any other.
    mutating func closed(
        present: [CockpitQuestion], now: Date, owed: (CockpitQuestion) -> Bool = { _ in false },
    ) -> [CockpitQuestion] {
        let current = Dictionary(present.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var closed: [CockpitQuestion] = []
        for (id, question) in seen where current[id] == nil {
            guard !owed(question) else {
                outlived[id] = question
                goneSince[id] = nil
                continue
            }
            outlived[id] = nil
            let since = goneSince[id] ?? now
            if now.timeIntervalSince(since) >= Self.closedAfter {
                closed.append(question)
                seen[id] = nil
                goneSince[id] = nil
            } else {
                goneSince[id] = since
            }
        }
        for id in current.keys {
            goneSince[id] = nil
            outlived[id] = nil
            restoredUntil[id] = nil
        }
        seen.merge(current) { _, new in new }
        restoredUntil = restoredUntil.filter { seen[$0.key] != nil && $0.value > now }
        return closed
    }

    /// Takes back questions still owed when the Cockpit quit, as the Inbox kept them: owed again, and
    /// closing by the same rules as before. Their sessions start again with the Cockpit, so until
    /// `restartGrace` has passed one that does not run yet still counts as running (`restoring`).
    /// A question tracked already stays as it is; restoring happens once per run.
    mutating func restore(_ questions: [CockpitQuestion], now: Date) {
        didRestore = true
        for question in questions where seen[question.id] == nil {
            seen[question.id] = question
            outlived[question.id] = question
            restoredUntil[question.id] = now + Self.restartGrace
        }
    }

    static let restartGrace: TimeInterval = 10 * 60
    /// An unanswered turn-end question whose session moved on ages out after 24 hours (TC#320).
    static let owedMaxAge: TimeInterval = 24 * 60 * 60

    /// The restored questions whose sessions may still be starting (`restore`), by ID.
    func restoring(at now: Date) -> Set<String> {
        Set(restoredUntil.filter { now < $0.value }.keys)
    }

    /// Whether a question gone from its session's reads is still the user's to answer (user decision
    /// 17.11.2026). Only a session's own question at the end of a turn can be: it leaves the reads when
    /// the session takes any new turn, and a note, a handback or a hook's feedback is no answer (168 of
    /// 180 Inbox questions marked "Verfallen" until 17.11.2026 went this way). A dialog leaves the reads
    /// when it closes, which is an answer or a cancel, so it closes as before. `userTurn` is when the user,
    /// or the coordinator answering for them, last wrote to the session; a turn since `askedAt` settles it.
    static func isOwed(_ question: CockpitQuestion, sessionRuns: Bool, userTurn: Date?, now: Date? = nil) -> Bool {
        guard sessionRuns, question.route == .terminal, question.source == .turnEnd, question.dialog == nil,
              let askedAt = question.askedAt else { return false }
        if let now, now.timeIntervalSince(askedAt) > Self.owedMaxAge {
            return false
        }
        return userTurn.map { $0 < askedAt } ?? true
    }
}
