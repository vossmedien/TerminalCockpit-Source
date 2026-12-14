import CoreDomain
import Foundation

/// What YOLO's answer chain did with each question instance: when it first saw it, whether its answer
/// is on the way, done or given up, whether its critical notice was logged, and whether the user ever
/// snoozed it. Every question gone from the sessions is forgotten, so an answer given on any channel
/// (Mac, iPhone, Pling, the tile) closes it for the chain too.
@MainActor
final class CockpitYoloAnswerLedger {
    static let shared = CockpitYoloAnswerLedger()
    static let retryDelay: TimeInterval = 30
    static let maxAttempts = 5

    enum Outcome: Equatable {
        case answered
        case retry
        case gaveUp
    }

    struct Step: Equatable {
        let key: String
        let question: CockpitQuestion
        let verdict: CockpitYoloAnswerVerdict
    }

    /// Where workers and their owners are looked up; tests give their own.
    var workerLinks: @MainActor () -> CockpitWorkerLinks = { .shared }
    /// Per dialog instance (`dialogKey`): a page read alike or unread for one tick keeps its grace.
    private(set) var firstSeen: [String: Date] = [:]
    private(set) var settled = Set<String>()
    private(set) var inFlight = Set<String>()
    private var inFlightDialogs: [String: String] = [:]
    private var retryAt: [String: Date] = [:]
    private var attempts: [String: Int] = [:]
    /// Dialog instances (`dialogKey`) the chain left to the user as critical, with the reason: theirs for
    /// good, whatever a later read of the screen says (#160).
    private var critical: [String: String] = [:]
    /// Dialog instances (`dialogKey`) the chain gave up on: the user's again, with their banner.
    private var givenUp = Set<String>()
    /// Dialog instances the user snoozed (`dialogKey`): theirs for good, also once the snooze ran out.
    private var userOwned = Set<String>()
    /// Dialogs the chain answered a page of: their next page needs no grace of its own.
    private var answeredDialogs = Set<String>()
    /// Per session the selection its last answered question covered (when it stood since) and when the
    /// answer went in, for `echoesAnswer`.
    private var echoes: [SessionID: (selectionSince: Date, answeredAt: Date)] = [:]
    /// How long a selection that stood before an answer is still taken for the answered dialog.
    static let echoHold: TimeInterval = 60

    /// One instance of a question: the same words asked again after an answer are another one, and so is
    /// each page of a dialog.
    static func key(_ question: CockpitQuestion) -> String {
        dialogKey(question) + "|" + (question.dialogOccurrenceKey ?? question.choicePrompt ?? "")
    }

    /// The question instance without its page. A native occurrence is the question itself, whatever words
    /// the screen lent its read (`id` holds them).
    static func dialogKey(_ question: CockpitQuestion) -> String {
        if let occurrence = question.occurrenceID {
            return question.sessionID.rawValue.uuidString + "|native|" + occurrence
        }
        return question.id + "|" + (question.askedAt.map { String(Int($0.timeIntervalSince1970)) } ?? "")
    }

    /// Keeps only what still belongs to an open question (`present`: all the sessions ask, snoozed and
    /// delivering ones included); an answer on its way stays claimed.
    func retain(_ present: [CockpitQuestion]) {
        let kept = Set(present.map(Self.key)).union(inFlight)
        let dialogs = Set(present.map(Self.dialogKey)).union(inFlightDialogs.values)
        firstSeen = firstSeen.filter { dialogs.contains($0.key) }
        settled.formIntersection(kept)
        retryAt = retryAt.filter { kept.contains($0.key) }
        attempts = attempts.filter { kept.contains($0.key) }
        critical = critical.filter { dialogs.contains($0.key) }
        givenUp.formIntersection(dialogs)
        userOwned.formIntersection(dialogs)
        answeredDialogs.formIntersection(dialogs)
    }

    /// Whether the question is the user's for good: snoozed by them, left to them as critical, or given
    /// up by the chain.
    func leavesToUser(_ question: CockpitQuestion) -> Bool {
        let dialog = Self.dialogKey(question)
        return userOwned.contains(dialog) || critical[dialog] != nil || givenUp.contains(dialog)
    }

    func markUserOwned(_ questions: [CockpitQuestion]) {
        userOwned.formUnion(questions.map(Self.dialogKey))
    }

    /// YOLO off, STOP or the launch hold: the grace starts again once the chain runs; what was decided stays.
    func pauseClock() {
        firstSeen.removeAll()
        retryAt.removeAll()
    }

    /// The steps due now. An answer step is claimed at once, so no tick sends it twice; a critical one
    /// is returned once per question instance, for its notice, and the instance is the user's from then
    /// on. `decide` gets when the chain first saw it.
    func plan(
        _ open: [CockpitQuestion], now: Date, decide: (CockpitQuestion, Date) -> CockpitYoloAnswerVerdict,
    ) -> [Step] {
        var steps: [Step] = []
        for question in open {
            let key = Self.key(question), dialog = Self.dialogKey(question)
            let seen = firstSeen[dialog] ?? now
            firstSeen[dialog] = seen
            guard !settled.contains(key), !inFlight.contains(key), !inFlightDialogs.values.contains(dialog),
                  !userOwned.contains(dialog), critical[dialog] == nil, !givenUp.contains(dialog),
                  retryAt[key].map({ $0 <= now }) ?? true
            else { continue }
            let since = answeredDialogs.contains(dialog) ? .distantPast : seen
            let verdict = decide(question, since)
            switch verdict {
            case let .critical(reason):
                critical[dialog] = reason
                steps.append(.init(key: key, question: question, verdict: verdict))
            case .answer:
                inFlight.insert(key)
                inFlightDialogs[key] = dialog
                steps.append(.init(key: key, question: question, verdict: verdict))
            case .userOnly, .wait:
                continue
            }
        }
        return steps
    }

    /// Returns true when the chain gave the question up without an answer: it stays with the user.
    @discardableResult
    func finish(_ step: Step, _ outcome: Outcome, now: Date = Date()) -> Bool {
        let key = step.key
        inFlight.remove(key)
        inFlightDialogs[key] = nil
        attempts[key, default: 0] += 1
        switch outcome {
        case .answered:
            settled.insert(key)
            retryAt[key] = nil
            answeredDialogs.insert(Self.dialogKey(step.question))
            return false
        case .gaveUp:
            settled.insert(key)
            givenUp.insert(Self.dialogKey(step.question))
            retryAt[key] = nil
            return true
        case .retry where attempts[key, default: 0] >= Self.maxAttempts:
            settled.insert(key)
            givenUp.insert(Self.dialogKey(step.question))
            retryAt[key] = nil
            return true
        case .retry:
            retryAt[key] = now.addingTimeInterval(Self.retryDelay)
            return false
        }
    }

    /// The chain's answer went in. `covered`: since when the selection stood that the answered question
    /// hid from the desk (`CockpitQuestionPlaces.merge` shows the session's question instead), nil when
    /// there was none or it showed as a card of its own.
    func noteAnswered(_ question: CockpitQuestion, covering covered: Date?, at now: Date) {
        echoes[question.sessionID] = covered.map { (selectionSince: $0, answeredAt: now) }
    }

    /// The dialog the chain just answered stays on the terminal's screen a moment after the key, and
    /// the session's question gives way to the selection read from that screen: a question without an
    /// occurrence, new to the chain and judged again. It rang 0.6 s after the answer, iPhone alert
    /// included (#160, build 2014). The very selection the answered question covered is that dialog, not
    /// a question; a new selection on the screen, a declared dialog or a minute without the screen moving
    /// on asks again.
    func echoesAnswer(_ question: CockpitQuestion, selectionSince: Date?, now: Date) -> Bool {
        guard question.occurrenceID == nil, question.origin == .screenSelection || question.origin == .hiddenList,
              let echo = echoes[question.sessionID], let since = selectionSince
        else { return false }
        return since == echo.selectionSince && now.timeIntervalSince(echo.answeredAt) < Self.echoHold
    }
}
