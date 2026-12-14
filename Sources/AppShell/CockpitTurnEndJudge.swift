import ClaudeCLIAdapter
import CoreDomain
import Foundation
import ReleaseChannelFeature

/// Whether a finished Claude turn needs the user. Only the reply convention's "❓ Entscheidung:" asks
/// (`ClaudeTranscript.closingQuestion`, TC#142, ADR 0067), and no model overrules it (ADR 0037): so Jev is
/// no longer asked at a turn end. It never makes a question of prose; it took one in seven status reports
/// for a question (TC#138, 21.11.2026). `question` stays the rule should a question reach it again.
@MainActor
enum CockpitTurnEndJudge {
    private static let evidence = CockpitJevEffectEvidence()
    /// Keys of the turns judged now, so the question pass does not drop their verdicts.
    private(set) static var keys = Set<String>()

    static func key(sessionID: SessionID, text: String) -> String {
        "turn-end|\(sessionID.rawValue.uuidString)|\(text.hashValue)"
    }

    /// The judged turns with the session and when the turn ended, for their outcome once they are over.
    private static var tracked: [String: (sessionID: SessionID, endedAt: Date?)] = [:]
    /// The user answering within this long counts as the turn having asked them.
    nonisolated static let answerWindow: TimeInterval = 10 * 60

    /// Keeps the current turns and settles the verdicts of turns that are over, from what followed them.
    static func update(
        _ current: [String: (sessionID: SessionID, endedAt: Date?)],
        transcripts: [SessionID: ClaudeTranscript], jev: CockpitJev = .shared,
    ) {
        for (key, turn) in tracked where current[key] == nil {
            guard let record = jev.cache[key]?[.turnEnd], record.outcome == nil,
                  let messages = transcripts[turn.sessionID]?.messages,
                  let outcome = outcome(after: turn.endedAt, in: messages)
            else { continue }
            jev.settle(record, outcome: outcome.rawValue, source: .turnContinuationHeuristic)
        }
        tracked = current
        keys = Set(current.keys)
        evidence.retain(keys: keys)
    }

    /// The judged turns of this pass, keyed like their verdicts.
    static func update(_ judged: [SessionID: ClaudeAttention], reads: [(SessionID, ClaudeTranscript)]) {
        let transcripts = Dictionary(reads, uniquingKeysWith: { first, _ in first })
        var current: [String: (sessionID: SessionID, endedAt: Date?)] = [:]
        for (id, attention) in judged {
            guard let text = attention.turnEnd else { continue }
            current[key(sessionID: id, text: text)] = (id, transcripts[id]?.messages.last?.date)
        }
        update(current, transcripts: transcripts)
    }

    /// The user's own next message soon after the turn: it asked them. A Cockpit message or the session
    /// going on by itself: it only reported. A late own message (the user away, answering from the
    /// iPhone) says neither. Without a next message there is no outcome yet.
    nonisolated static func outcome(
        after endedAt: Date?, in messages: [ClaudeTranscript.Message],
    ) -> DecisionCatalog.TurnEnd? {
        guard let endedAt else { return nil }
        let next = messages.first { ($0.date ?? .distantPast) > endedAt }
        guard let next else { return nil }
        guard next.role == .user, !next.text.hasPrefix("[Cockpit") else { return .informs }
        let soon = (next.date ?? endedAt).timeIntervalSince(endedAt) <= answerWindow
        return soon ? .asksUser : nil
    }

    static func judge(
        _ attention: inout ClaudeAttention,
        sessionID: SessionID,
        project: String,
        jev: CockpitJev = .shared,
    ) {
        // A reply marked "❓ Entscheidung:" asks by the reply convention (ADR 0037); no model overrules it.
        // Nothing to take back: a turn without a marked question costs no verdict, and a marked one is
        // never overruled (TC#142).
        guard let text = attention.turnEnd, attention.question != nil, attention.flag?.marker != .decision
        else { return }
        let fallback = attention.question
        let key = key(sessionID: sessionID, text: text)
        let mode = jev.mode(.turnEnd, project: project)
        // What the question needs travels in the same call: it shapes the answers read from a prose
        // question (TC#147). Never a call of its own while the turn's end is not judged.
        let kindMode = jev.mode(.questionKind, project: project)
        let sites: [DecisionSite] = mode == .off || kindMode == .off ? [.turnEnd] : [.turnEnd, .questionKind]
        let records = jev.verdicts(key: key, sites: sites, project: project) {
            DecisionRequest(
                sites: sites, project: project, sessionID: sessionID,
                state: DecisionState(goal: "", screenTail: "", lastMessage: String(text.suffix(2000))),
                baselines: [
                    .turnEnd: (fallback == nil ? DecisionCatalog.TurnEnd.informs : .asksUser).rawValue,
                    .questionKind: kindBaseline(text).rawValue,
                ],
            )
        }
        apply(question(
            text: text, fallback: fallback, mode: mode, record: records?[.turnEnd],
            threshold: jev.settings.threshold(for: .turnEnd), awaiting: jev.isAwaiting(key: key),
        ), to: &attention)
        attention.questionKind = questionKind(
            records?[.questionKind], mode: kindMode, threshold: jev.settings.threshold(for: .questionKind),
        )
        if let record = records?[.turnEnd],
           let status = gateEffect(fallback: fallback, question: attention.question, mode: mode, record: record),
           let effect = evidence.observe(
               key: key, kind: .questionPresented, status: status,
               reason: status == .prevented ? .confidencePassed : .missingEvidence,
           ) {
            jev.recordEffect(record, effect: effect)
        }
    }

    /// Live and confident, Jev may take the marked question back; while its verdict is due the question
    /// waits; otherwise the marker stands. Prose never becomes a question (TC#142, ADR 0067).
    nonisolated static func question(
        text _: String, fallback: String?, mode: DecisionMode, record: DecisionRecord?, threshold: Double,
        awaiting: Bool,
    ) -> String? {
        guard mode == .live else { return fallback }
        if let record, record.mode == .live, record.site == .turnEnd, record.confidence >= threshold {
            switch record.verdict {
            case DecisionCatalog.TurnEnd.informs.rawValue: return nil
            default: return fallback
            }
        }
        return awaiting && record == nil ? nil : fallback
    }

    /// Jev's live, confident reading of what the question needs; anything less leaves the words alone.
    nonisolated static func questionKind(
        _ record: DecisionRecord?, mode: DecisionMode, threshold: Double,
    ) -> DecisionCatalog.QuestionKind? {
        guard mode == .live, let record, record.mode == .live, record.site == .questionKind,
              record.confidence >= threshold else { return nil }
        return DecisionCatalog.QuestionKind(rawValue: record.verdict)
    }

    /// What the words alone make of the question, for the shadow comparison.
    nonisolated static func kindBaseline(_ text: String) -> DecisionCatalog.QuestionKind {
        let options = QuestionDerivedChoices.options(in: text)
        if options.isEmpty {
            return .open
        }
        return [["Ja", "Nein"], ["Yes", "No"]].contains(options) ? .yesNo : .choice
    }

    /// The Inbox keys a question by its occurrence: one Jev found had none, so no entry, only a tile
    /// dialog that could neither be answered nor archived, beside the word list's entry (TC#138).
    nonisolated static func apply(_ question: String?, to attention: inout ClaudeAttention) {
        attention.question = question
        if question != nil, attention.questionOccurrenceID == nil {
            attention.questionOccurrenceID = attention.turnEndOccurrenceID
        }
    }

    /// Compare eligibility at this judge, not eventual rendering or command delivery.
    nonisolated static func gateEffect(
        fallback: String?, question: String?, mode: DecisionMode, record: DecisionRecord,
    ) -> DecisionEffect.Status? {
        guard mode == .live, record.mode == .live, record.site == .turnEnd else { return nil }
        if fallback != nil, question == nil {
            return .prevented
        }
        if fallback == nil, question != nil {
            return .unknown
        }
        return nil
    }
}
