import CoreDomain
import Foundation
import OrchestrationFeature

/// The prefilter before a coordinator round: Jev judges each supervised session from goal, screen end and
/// last message. Live and confident "working", "needs user" or "done" skip the round; everything else,
/// every failure and the shadow mode keep today's round.
@MainActor
final class CockpitJevTriage: OrchestrationSessionTriaging {
    struct SessionView {
        let project: String
        let screenTail: String
        let contract: DelegationContract?

        init(project: String, screenTail: String, contract: DelegationContract? = nil) {
            self.project = project
            self.screenTail = screenTail
            self.contract = contract
        }
    }

    /// What decides whether a verdict still holds: the situation as the model would read it, with
    /// counters, timers and spinners neutralised so a ticking screen does not count as a new one.
    private struct Situation: Equatable {
        let project: String
        let sessionID: SessionID
        let status: String
        let fingerprint: String
        let mode: DecisionMode
        let generation: UInt64
        let nativeState: OrchestrationTriageNativeState?
    }

    private struct CachedVerdict {
        let situation: Situation
        let record: DecisionRecord
        let at: Date
        let lifetime: TimeInterval
    }

    /// An unchanged situation is judged again after this long, so a long standstill is still noticed;
    /// each further unchanged judgement waits twice as long, up to `longestLifetime`. On 27.09. 590 of 864
    /// verdicts judged the same usage-limit screens every 15 minutes.
    static let verdictLifetime: TimeInterval = 15 * 60
    static let longestLifetime: TimeInterval = 4 * 60 * 60

    private let jev: CockpitJev
    private let session: @MainActor (SessionID) -> SessionView?
    private let now: @MainActor () -> Date
    private var cached: [OrchestrationTaskID: CachedVerdict] = [:]
    private var inFlight: [OrchestrationTaskID: Situation] = [:]
    private var open: [OrchestrationTaskID: [DecisionRecord]] = [:]
    private let evidence = CockpitJevTriageEvidence()

    init(
        jev: CockpitJev = .shared, now: @escaping @MainActor () -> Date = { Date() },
        session: @escaping @MainActor (SessionID) -> SessionView?,
    ) {
        self.jev = jev
        self.now = now
        self.session = session
    }

    func triage(_ inputs: [OrchestrationTriageInput]) async -> [OrchestrationTaskID: OrchestrationTriageVerdict] {
        var requests: [(OrchestrationTaskID, DecisionRequest)] = []
        var situations: [OrchestrationTaskID: Situation] = [:]
        var verdicts: [OrchestrationTaskID: OrchestrationTriageVerdict] = [:]
        for input in inputs {
            guard let view = session(input.sessionID) else { continue }
            guard input.nativeState?.requiresAssessment != true else {
                cached[input.taskID] = nil
                inFlight[input.taskID] = nil
                continue
            }
            let mode = jev.mode(.sessionState, project: view.project)
            guard mode != .off, !Self.isLimitMenu(view.screenTail) else {
                cached[input.taskID] = nil
                continue
            }
            let state = decisionState(input, view: view)
            let situation = Situation(
                project: view.project, sessionID: input.sessionID, status: input.status,
                fingerprint: Self.fingerprint(state), mode: mode, generation: jev.generation,
                nativeState: input.nativeState,
            )
            if let prior = cached[input.taskID], prior.situation == situation,
               now().timeIntervalSince(prior.at) < prior.lifetime {
                verdicts[input.taskID] = verdict(prior.record, revision: input.nativeState?.sourceRevision)
                continue
            }
            guard inFlight[input.taskID] != situation else { continue }
            inFlight[input.taskID] = situation
            situations[input.taskID] = situation
            requests.append((input.taskID, DecisionRequest(
                sites: [.sessionState], project: view.project, sessionID: input.sessionID, state: state,
                baselines: [.sessionState: DecisionCatalog.SessionState.orchestratorCanAnswer.rawValue],
            )))
        }
        await verdicts.merge(consult(requests, situations: situations)) { _, new in new }
        evidence.begin(verdicts, records: cached.mapValues(\.record), jev: jev, at: now())
        return verdicts
    }

    private func consult(
        _ requests: [(OrchestrationTaskID, DecisionRequest)], situations: [OrchestrationTaskID: Situation],
    ) async -> [OrchestrationTaskID: OrchestrationTriageVerdict] {
        var verdicts: [OrchestrationTaskID: OrchestrationTriageVerdict] = [:]
        let priors = cached
        for (id, records) in await jev.consultAll(requests) {
            guard let record = records[.sessionState], let situation = situations[id] else { continue }
            open[id, default: []].append(record)
            guard inFlight[id] == situation else { continue }
            let lifetime = Self.lifetime(
                after: priors[id].flatMap { $0.situation == situation ? $0.lifetime : nil },
                screen: requests.first { $0.0 == id }.map(\.1.state.screenTail) ?? "",
            )
            cached[id] = CachedVerdict(situation: situation, record: record, at: now(), lifetime: lifetime)
            verdicts[id] = verdict(record, revision: situation.nativeState?.sourceRevision)
        }
        for (id, situation) in situations where inFlight[id] == situation {
            inFlight[id] = nil
        }
        return verdicts
    }

    /// How long a verdict holds while its situation stays the same: doubled for each unchanged
    /// judgement, and at once the longest on a usage-limit screen. Never for good: a screen can stay
    /// the same after the limit reset, and a wrong verdict must be judged again.
    static func lifetime(after prior: TimeInterval?, screen: String) -> TimeInterval {
        if isLimitScreen(screen) {
            return longestLifetime
        }
        return prior.map { min(longestLifetime, $0 * 2) } ?? verdictLifetime
    }

    /// The CLI's own limit banner near the bottom, not a rate limit a project's output mentions.
    static func isLimitScreen(_ screen: String) -> Bool {
        let lines = screen.split(whereSeparator: \.isNewline)
            .filter { !$0.allSatisfy(\.isWhitespace) }.suffix(limitBannerLines)
        let text = lines.joined(separator: "\n").lowercased()
        return limitPhrases.contains { text.contains($0) }
    }

    /// Claude's usage-limit menu waits for the reset, not for the user: Jev never judges it, so it
    /// cannot ring "braucht dich" (C8035840 at 01:05:30 on 21.11.2026); the Cockpit goes on after the reset.
    static func isLimitMenu(_ screen: String) -> Bool {
        ClaudeUsageLimitMenu.isShown(on: screen)
    }

    private static let limitBannerLines = 12
    private static let limitPhrases = [
        "you've hit your", "usage limit reached", "hit usage limits", "limit will reset", "limit reached · resets",
        "limit reached ∙ resets", "nutzungslimit erreicht",
    ]

    private func decisionState(_ input: OrchestrationTriageInput, view: SessionView) -> DecisionState {
        DecisionState(
            goal: input.goal, screenTail: view.screenTail.isEmpty ? input.status : view.screenTail,
            lastMessage: input.recentMessages.last ?? "",
            contract: view.contract.map { OrchestrationController.contractText($0) },
        )
    }

    /// Digits become one placeholder and spinner glyphs and whitespace runs disappear.
    static func fingerprint(_ state: DecisionState) -> String {
        [state.goal, normalized(state.screenTail), state.lastMessage, state.contract ?? ""]
            .joined(separator: "\u{1F}")
    }

    static func normalized(_ text: String) -> String {
        let digits = text.replacingOccurrences(of: "[0-9]+", with: "#", options: .regularExpression)
        let glyphs = digits.unicodeScalars.filter { scalar in
            !(0x2800 ... 0x28FF).contains(scalar.value) && !spinnerGlyphs.contains(scalar)
        }
        return String(String.UnicodeScalarView(glyphs))
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private static let spinnerGlyphs = Set("✻✶✢✳✽✺·•⏺◐◓◑◒".unicodeScalars)

    func settle(_ outcomes: [OrchestrationTaskID: String]) {
        for (id, outcome) in outcomes {
            for record in open.removeValue(forKey: id) ?? [] {
                jev.settle(record, outcome: outcome, source: .coordinatorProxy)
            }
        }
    }

    func noteSkippedRound(_ verdicts: [OrchestrationTaskID: OrchestrationTriageVerdict]) {
        guard evidence.matchesCompleteRound(verdicts) else { return }
        noteFilteredSessions(verdicts, roundSkipped: true)
    }

    func noteFilteredSessions(
        _ skipped: [OrchestrationTaskID: OrchestrationTriageVerdict], roundSkipped: Bool,
    ) {
        let confirmed = evidence.confirm(skipped, roundSkipped: roundSkipped, jev: jev, at: now())
        for id in confirmed {
            open[id] = nil
        }
    }

    private func verdict(_ record: DecisionRecord, revision: String?) -> OrchestrationTriageVerdict {
        OrchestrationTriageVerdict(
            state: record.verdict, confidence: record.confidence, skips: skips(record),
            operationID: UUID(), sourceRevision: revision,
        )
    }

    private func skips(_ record: DecisionRecord) -> Bool {
        record.mode == .live && jev.mode(.sessionState, project: record.project) == .live
            && DecisionSessionStates.skips(record.verdict)
            && record.confidence >= jev.settings.threshold(for: .sessionState)
    }

    func delegationSuggestion(for id: OrchestrationTaskID, revision: String) -> DecisionDelegationRecommendation? {
        guard let entry = cached[id], entry.situation.nativeState?.sourceRevision == revision,
              entry.situation.generation == jev.generation, now().timeIntervalSince(entry.at) < entry.lifetime,
              jev.mode(.sessionState, project: entry.record.project) != .off else { return nil }
        return DecisionDelegationRecommendation(record: entry.record, minimumConfidence: jev.settings.threshold(
            for: .sessionState,
        ))
    }
}
