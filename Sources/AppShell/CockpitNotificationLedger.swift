import CoreDomain
import CryptoKit
import Foundation

/// Which question each session's banner last showed, kept across restarts. A session is announced
/// once for the same question within half an hour, and at most every few minutes when the wording
/// changes; a restart or a coordinator rephrasing a question does not ring again.
struct CockpitNotificationLedger {
    static let key = "cockpit.questions.notified-by-session"
    static let sameQuestionQuiet: TimeInterval = 30 * 60
    static let changedQuestionQuiet: TimeInterval = 3 * 60
    /// How long after its ring a session's banner stands for the situation it rang for, while nothing
    /// reached the session: another read of that situation takes the banner over without a sound. The
    /// turn's end, then its dialog or the selection on screen, a hidden tile's list, then the live one,
    /// rang a banner each (30.09.2026).
    static let situationWindow: TimeInterval = sameQuestionQuiet
    var defaults: UserDefaults = .cockpit

    enum Delivery: Equatable {
        /// A really new question: the session's banner rings.
        case ring
        /// The situation the session's banner shows, read another way: the banner takes it over
        /// without a sound.
        case replace
        /// Quiet for now (`shouldPost`); it rings once the quiet time is over.
        case hold
    }

    /// Records the banner the question gets, unless it is held. `present` are the IDs of the questions
    /// the sessions show in this read; `inputAt` is when the user or a message last reached the
    /// question's session (a key in its tile, a pressed option, an answer, a message).
    func delivery(
        for question: CockpitQuestion, now: Date = Date(), present: Set<String> = [], inputAt: Date? = nil,
        record: Bool = true,
    ) -> Delivery {
        if let entry = entries()[question.sessionID.rawValue.uuidString],
           Self.continues(entry, with: question, now: now, present: present, inputAt: inputAt) {
            if record {
                recordBanner(question, rang: false, now: now)
            }
            return .replace
        }
        return shouldPost(question, now: now, record: record) ? .ring : .hold
    }

    /// The banner's situation still stands: its question has not closed, it rang within the window and
    /// nothing reached the session since; an answer typed in the tile or a pressed option makes the
    /// next question a new one. The question is that situation read another way: the same words or
    /// the same read, the same dialog page (a hidden tile, then the live one), or the question the
    /// banner showed gave way to it, from a read of another kind or of the same instance.
    private static func continues(
        _ entry: [String: Any], with question: CockpitQuestion, now: Date, present: Set<String>, inputAt: Date?,
    ) -> Bool {
        guard entry["c"] == nil, let rang = entry["t"] as? Double, now.timeIntervalSince1970 - rang < situationWindow,
              (inputAt?.timeIntervalSince1970 ?? 0) <= rang
        else { return false }
        if entry["f"] as? String == fingerprint(of: question) || rang == now.timeIntervalSince1970 {
            return true
        }
        // Pages of a dialog: another prompt or other options is the next page, which rings.
        if let offered = entry["o"] as? String, !offered.isEmpty, !question.choices.isEmpty {
            return offered == options(of: question) && samePrompt(prompt(of: question), entry["p"] as? String)
        }
        guard !present.contains(where: { digest($0) == entry["q"] as? String }),
              let shown = (entry["s"] as? String).flatMap(CockpitQuestionSource.init(rawValue:))
        else { return false }
        let source = question.source
        let sameInstance = question.askedAt.map { $0.timeIntervalSince1970 == entry["a"] as? Double } ?? false
        return source.family != shown.family || source == .hiddenList || shown == .hiddenList || sameInstance
    }

    func shouldPost(_ question: CockpitQuestion, now: Date = Date(), record: Bool = true) -> Bool {
        let entries = entries()
        let session = question.sessionID.rawValue.uuidString
        let fingerprint = Self.fingerprint(of: question)
        if let entry = entries[session], let time = entry["t"] as? Double {
            // The next page of a terminal dialog (another question or other options) rings at once:
            // someone answering it from a notification needs the next one now. Reworded prose waits.
            let changedQuiet = question.choices.isEmpty ? Self.changedQuestionQuiet : 0
            // Closed in between, the same question is a new one and waits like a changed one.
            let same = entry["f"] as? String == fingerprint && entry["c"] == nil
            let quiet = same ? Self.sameQuestionQuiet : changedQuiet
            if now.timeIntervalSince1970 - time < quiet {
                return false
            }
        }
        if record {
            recordBanner(question, rang: true, now: now)
        }
        return true
    }

    /// The session's banner shows this question now: its words, its page, where it was read and, when
    /// it `rang`, when; a question it took over silently keeps the time of the ring.
    func recordBanner(_ question: CockpitQuestion, rang: Bool, now: Date = Date()) {
        var entries = entries()
        let session = question.sessionID.rawValue.uuidString
        let time = rang ? nil : entries[session]?["t"] as? Double
        var entry: [String: Any] = [
            "f": Self.fingerprint(of: question), "t": time ?? now.timeIntervalSince1970, "q": Self.digest(question.id),
            "o": Self.options(of: question), "p": Self.prompt(of: question), "s": question.source.rawValue,
        ]
        entry["a"] = question.askedAt?.timeIntervalSince1970
        entries[session] = entry
        entries = entries.filter { now.timeIntervalSince1970 - (($0.value["t"] as? Double) ?? 0) < 24 * 60 * 60 }
        defaults.set(entries, forKey: Self.key)
    }

    /// Whether the session's banner, as last recorded, shows this question: after a restart only the
    /// ledger knows. Without a record it may.
    func bannerShows(_ question: CockpitQuestion) -> Bool {
        guard let shown = entries()[question.sessionID.rawValue.uuidString]?["q"] as? String else { return true }
        return shown == Self.digest(question.id)
    }

    /// The question closed: the same one again later is a new dialog and rings like a changed one
    /// (a dialog at once); another question keeps the quiet of the last announcement. Only the
    /// question the session's banner shows closes the banner: an older wording that went after the
    /// banner took the newer one leaves it open.
    func forget(_ question: CockpitQuestion) {
        let owner = Self.digest(question.id)
        let announced = announcedEntries()
        if announced.contains(where: { $0.value["q"] as? String == owner }) {
            defaults.set(announced.filter { $0.value["q"] as? String != owner }, forKey: Self.announcedKey)
        }
        guard bannerShows(question) else { return }
        closeBanner(of: question.sessionID)
    }

    /// The session's banner went (its question answered or closed): the next question is a new one.
    func closeBanner(of session: SessionID) {
        var entries = entries()
        guard var entry = entries[session.rawValue.uuidString] else { return }
        entry["c"] = true
        entries[session.rawValue.uuidString] = entry
        defaults.set(entries, forKey: Self.key)
    }

    private func entries() -> [String: [String: Any]] {
        defaults.dictionary(forKey: Self.key) as? [String: [String: Any]] ?? [:]
    }

    private static func options(of question: CockpitQuestion) -> String {
        question.choices.isEmpty ? "" : digest(TerminalChoicePage.key(prompt: nil, options: question.choices))
    }

    /// A page's prompt, letters and digits only: the headless and the live read of a page break and
    /// cut its lines differently.
    private static func prompt(of question: CockpitQuestion) -> String {
        fingerprint(of: question.choicePrompt ?? "")
    }

    /// The same prompt, one read perhaps cut shorter; a page whose prompt was not read counts by its
    /// options alone.
    private static func samePrompt(_ prompt: String, _ shown: String?) -> Bool {
        guard let shown, !prompt.isEmpty, !shown.isEmpty else { return true }
        return prompt.hasPrefix(shown) || shown.hasPrefix(prompt)
    }

    /// Notice keys (`CockpitQuestionCenter.noticeKey`) that rang and whose question has not closed
    /// since, kept across restarts and missed reads: the in-memory list alone let the same open
    /// questions ring again after a restart and after a read that missed them, each time the half
    /// hour above was over (01:10, 01:40 and 01:42 on 30.09.2026). Only digests and the session's ID
    /// are kept.
    static let announcedKey = "cockpit.questions.announced"

    func wasAnnounced(_ noticeKey: String) -> Bool {
        announcedEntries()[Self.digest(noticeKey)] != nil
    }

    func recordAnnounced(_ noticeKey: String, of question: CockpitQuestion, now: Date = Date()) {
        var entries = announcedEntries().filter {
            now.timeIntervalSince1970 - (($0.value["t"] as? Double) ?? 0) < 24 * 60 * 60
        }
        entries[Self.digest(noticeKey)] = [
            "q": Self.digest(question.id), "s": question.sessionID.rawValue.uuidString, "t": now.timeIntervalSince1970,
        ]
        defaults.set(entries, forKey: Self.announcedKey)
    }

    /// Questions announced before a restart that are no longer open (`open` holds question IDs):
    /// the same dialog asked again after the resume rings like one that closed, instead of staying
    /// silent next to an open question whose banner the sweep took. A session's banner closes only
    /// when it showed one of them, as in `forget`; a record of the earlier kind names no question.
    func forgetAnnounced(except open: Set<String>) {
        let owners = Set(open.map(Self.digest))
        let announced = announcedEntries()
        let closed = announced.filter { !owners.contains($0.value["q"] as? String ?? "") }
        guard !closed.isEmpty else { return }
        defaults.set(announced.filter { closed[$0.key] == nil }, forKey: Self.announcedKey)
        let questions = Set(closed.values.compactMap { $0["q"] as? String })
        let sessions = Set(closed.values.compactMap { $0["s"] as? String })
        var entries = entries()
        for (session, entry) in entries where sessions.contains(session) {
            if (entry["q"] as? String).map(questions.contains) ?? true {
                entries[session]?["c"] = true
            }
        }
        defaults.set(entries, forKey: Self.key)
    }

    private func announcedEntries() -> [String: [String: Any]] {
        defaults.dictionary(forKey: Self.announcedKey) as? [String: [String: Any]] ?? [:]
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// A dialog page is its step and its options too: two pages may repeat the same lines above.
    static func fingerprint(of question: CockpitQuestion) -> String {
        let page = ([question.choicePrompt ?? ""] + question.choices.map(\.plainLabel)).joined(separator: "|")
        return fingerprint(of: page + question.question)
    }

    /// Letters and digits of the question's start, so spacing and punctuation do not count.
    static func fingerprint(of text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(160))
    }
}
