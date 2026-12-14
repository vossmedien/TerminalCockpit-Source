import CockpitInboxFeature
import CoreDomain
import Foundation

/// "Zurückstellen" of the Mac's questions, kept across restarts (W9, 26.11.2026). A question put off
/// leaves the cards, the waiting count and its banner until its time is up, then comes back exactly
/// once as a new banner. It answers nothing: closing the question anywhere (iPhone, web, MCP, the
/// tile) ends it, and so does bringing it back by hand.
@MainActor
struct CockpitQuestionSnoozeStore {
    static let defaultsKey = "cockpit.questions.snoozed"
    /// Where the snoozes are kept; tests use their own suite.
    let store: UserDefaults
    private(set) var ledger: InboxSnoozeLedger

    init(store: UserDefaults = .cockpit) {
        self.store = store
        let saved = store.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode(InboxSnoozeLedger.self, from: $0) } ?? InboxSnoozeLedger()
        ledger = Self.migrated(saved)
        if ledger != saved {
            save()
        }
    }

    /// A Claude dialog put off before its key lost the screen's page (`page(of:)`) keeps its snooze.
    static func migrated(_ saved: InboxSnoozeLedger) -> InboxSnoozeLedger {
        var ledger = saved
        for (key, entry) in saved.entries {
            // A console question's page (`api:`) is part of its key today and stays.
            guard let range = key.range(of: #"^[0-9A-F-]{36}\|native\|toolu_[^|]+\|"#, options: .regularExpression),
                  range.upperBound != key.endIndex, !key[range.upperBound...].hasPrefix("api:")
            else { continue }
            let current = String(key[..<range.upperBound])
            ledger.end(key)
            if (ledger.entries[current]?.until ?? .distantPast) < entry.until {
                ledger.snooze(current, until: entry.until, now: entry.snoozedAt)
            }
        }
        return ledger
    }

    /// The question itself across reads and restarts: its session, its native occurrence or its words,
    /// and the dialog page. Not the route or when it was first read: a turn end, a dialog and a restart
    /// read the same question anew; the same words asked after an answer are another question only
    /// because the answer closed this one.
    static func key(_ question: CockpitQuestion) -> String {
        let instance = question.occurrenceID.map { "native|" + $0 } ?? question.id
        return question.sessionID.rawValue.uuidString + "|" + instance + "|" + page(of: question)
    }

    /// A native question's page only where its provider names it (a Codex request's source, a console
    /// question's page): the screen's page of a Claude dialog is `step:0` while it is recognised and
    /// the garbled prompt while it is not, so each other read was another key. A snooze then held for
    /// 25 s, the question rang and left the window, and an answer missed the entry (#161).
    static func page(of question: CockpitQuestion) -> String {
        guard question.occurrenceID != nil else {
            return question.dialogOccurrenceKey ?? CockpitQuestionChoiceNotifications.pageKey(of: question)
        }
        if case .codexAsync = question.route {
            return question.dialogOccurrenceKey ?? ""
        }
        return question.dialogOccurrenceKey.flatMap { $0.hasPrefix("api:") ? $0 : nil } ?? ""
    }

    func until(_ question: CockpitQuestion, now: Date) -> Date? {
        ledger.until(Self.key(question), now: now)
    }

    mutating func snooze(_ question: CockpitQuestion, until: Date, now: Date) {
        ledger.snooze(Self.key(question), until: until, now: now)
        save()
    }

    mutating func end(_ question: CockpitQuestion) {
        if ledger.end(Self.key(question)) {
            save()
        }
    }

    /// Snoozes end with their tile (#161: two of a tile closed hours before stood in the ledger long after
    /// they were due, waiting a week for their question). `tiles` are all the workspace keeps, archived
    /// ones included: a session gone from it asks nothing again, due or not. `stopped` are closed tiles
    /// without a running process: no read takes their due snoozes, a reopened tile asks anew. The key
    /// starts with the session.
    mutating func retain(tiles: Set<SessionID>, endingDueOf stopped: Set<SessionID>, now: Date) {
        let kept = Set(tiles.subtracting(stopped).map(\.rawValue.uuidString))
        let closed = Set(stopped.map(\.rawValue.uuidString))
        let ended = ledger.end { key, entry in
            let session = String(key.prefix { $0 != "|" })
            return closed.contains(session) ? entry.until <= now : !kept.contains(session)
        }
        if ended {
            save()
        }
    }

    /// The open questions whose time is up, each taken out so it comes back once.
    mutating func takeDue(_ open: [CockpitQuestion], now: Date) -> [CockpitQuestion] {
        let byKey = Dictionary(open.map { (Self.key($0), $0) }, uniquingKeysWith: { first, _ in first })
        let before = ledger
        let due = ledger.takeDue(open: Set(byKey.keys), now: now).compactMap { byKey[$0] }
        if ledger != before {
            save()
        }
        return due
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        store.set(data, forKey: Self.defaultsKey)
    }
}

/// A question put off, for the folded group "Zurückgestellt (n)" and `cockpit_inbox_decisions`.
struct CockpitSnoozedQuestion: Identifiable, Equatable {
    let question: CockpitQuestion
    let until: Date

    var id: String {
        question.id
    }
}
