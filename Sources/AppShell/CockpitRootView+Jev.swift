import CoreDomain
import Foundation

/// Jev's verdicts on the questions of the moment. Each situation is asked once; the loop reads the cached
/// verdict on a later tick. Nothing here acts unless a site is live; without a verdict today's rules apply.
extension CockpitRootView {
    enum JevRouting: Equatable {
        /// Show the question to the user now, without the settle.
        case userNow
        /// The coordinator can answer it. Every supervised question goes to the coordinator at once
        /// anyway, so this only feeds Jev's record.
        case coordinatorNow
        /// Keep the settle (`CockpitQuestionGate.supervisedSettle`).
        case unchanged
    }

    static func jevRouting(
        record: DecisionRecord?, currentMode: DecisionMode, threshold: Double,
    ) -> JevRouting {
        guard currentMode == .live, let record, record.mode == .live,
              record.confidence >= threshold
        else { return .unchanged }
        return record.verdict == DecisionCatalog.Responder.user.rawValue ? .userNow : .coordinatorNow
    }

    /// The key of one question situation: the same question while it stays on screen.
    func jevKey(sessionID: SessionID, since: Date?, context: String) -> String {
        if let since {
            return "q|\(sessionID.rawValue.uuidString)|\(Int(since.timeIntervalSince1970))"
        }
        return "c|\(sessionID.rawValue.uuidString)|\(context.hashValue)"
    }

    func jevKey(for question: CockpitQuestion) -> String {
        if !question.choices.isEmpty {
            return jevKey(sessionID: question.sessionID, since: nil, context: question.choiceContext)
        }
        return jevKey(
            sessionID: question.sessionID, since: CockpitQuestionLoop.waitingSince[question.sessionID],
            context: question.question,
        )
    }

    func jevState(for sessionID: SessionID, question: String) -> DecisionState {
        let screen = runtimeStore.runtime(for: sessionID)?.lifecycle.liveScreenText ?? ""
        let tail = screen.split(separator: "\n", omittingEmptySubsequences: false).suffix(40).joined(separator: "\n")
        let goal = orchestration?.state.tasks
            .first { !$0.isArchived && $0.responsibleSession?.sessionID == sessionID }?.source.goal ?? ""
        return DecisionState(
            goal: goal, screenTail: tail.isEmpty ? question : tail,
            lastMessage: orchestration?.nativeLastMessages[sessionID] ?? question,
        )
    }

    /// For a supervised session's question: who should answer, when the responder site is live and
    /// confident. Also starts the question-kind verdict for the same situation.
    func jevRouting(for session: WorkspaceSession, question: String, since: Date) -> JevRouting {
        let key = jevKey(sessionID: session.id, since: since, context: question)
        let sites: [DecisionSite] = [.questionKind, .responder]
        let records = CockpitJev.shared.verdicts(key: key, sites: sites, project: session.project) {
            DecisionRequest(
                sites: sites, project: session.project, sessionID: session.id,
                state: jevState(for: session.id, question: question),
                baselines: [
                    .responder: DecisionCatalog.Responder.orchestrator.rawValue,
                    .questionKind: OrchestrationYoloPolicy.isYesNoQuestion(question) ? "yes_no" : "open",
                ],
            )
        }
        return Self.jevRouting(
            record: records?[.responder], currentMode: CockpitJev.shared.mode(.responder, project: session.project),
            threshold: CockpitJev.shared.settings.threshold(for: .responder),
        )
    }

    /// Asks for verdicts on the shown questions and records how situations that ended were resolved.
    func consultJev(on questions: [CockpitQuestion]) {
        let projects = Set(workspaceSessions.map(\.project))
        if projects != CockpitJev.shared.knownProjects {
            CockpitJev.shared.knownProjects = projects
        }
        var current = Set<String>()
        for question in questions {
            let key = jevKey(for: question)
            current.insert(key)
            _ = CockpitJev.shared.verdicts(key: key, sites: jevSites(for: question), project: question.project) {
                jevRequest(for: question)
            }
        }
        for session in workspaceSessions {
            if let since = CockpitQuestionLoop.waitingSince[session.id] {
                current.insert(jevKey(sessionID: session.id, since: since, context: ""))
            }
        }
        current.formUnion(CockpitTurnEndJudge.keys)
        for records in CockpitJev.shared.forget(keysNotIn: current) {
            settleEnded(records)
        }
    }

    /// An approval asks "reversible" and "serves the goal"; a question its kind, and who can answer it unless
    /// the coordinator already escalated it to the user.
    /// An approval verdict only for a real terminal approval, whose first option agrees: 26.–29.09. the
    /// site judged option dialogs (AskUserQuestion) and held all 61, which no user answer could settle.
    /// Sensitive approvals keep the site: its rule stays the weaker of both signals, the gate for
    /// commands that cannot be undone.
    private func jevSites(for question: CockpitQuestion) -> [DecisionSite] {
        if !question.choices.isEmpty {
            return OrchestrationYoloPolicy.isTerminalApproval(question) ? [.approval] : []
        }
        if case .orchestration = question.route {
            return [.questionKind]
        }
        return [.questionKind, .responder]
    }

    private func jevRequest(for question: CockpitQuestion) -> DecisionRequest {
        let sites = jevSites(for: question)
        var request = DecisionRequest(
            sites: sites, project: question.project, sessionID: question.sessionID,
            state: jevState(for: question.sessionID, question: question.question),
        )
        if sites == [.approval] {
            let wordList = OrchestrationYoloPolicy.approval(question, in: yoloSettings) != nil
            request.baselines[.approval] = wordList ? ApprovalVerdict.approve : ApprovalVerdict.hold
        } else {
            request.baselines[.questionKind] = OrchestrationYoloPolicy.isYesNoQuestion(question.question)
                ? "yes_no" : "open"
            request.baselines[.responder] = DecisionCatalog.Responder.user.rawValue
        }
        return request
    }

    /// YOLO's settings with confirmation on, to learn what the word list would have decided.
    var yoloSettings: OrchestrationSettings {
        var settings = orchestration?.state.settings ?? OrchestrationSettings()
        settings.yolo = true
        return settings
    }

    /// A situation that ended without the user: the coordinator answered it when it delivered an answer
    /// to that session after the verdict.
    private func settleEnded(_ records: [DecisionSite: DecisionRecord]) {
        guard let responder = records[.responder], responder.outcome == nil,
              let sessionID = responder.sessionID
        else { return }
        let answered = orchestration?.state.journal.contains { decision in
            decision.actionKind == .answer && decision.target.sessionID.rawValue.uuidString == sessionID
                && [.accepted, .effective].contains(decision.deliveryState)
                && decision.updatedAt >= responder.at
        } ?? false
        if answered {
            CockpitJev.shared.settle(
                responder, outcome: DecisionCatalog.Responder.orchestrator.rawValue, source: .coordinatorProxy,
            )
        }
    }
}

extension CockpitRootView {
    /// Connects the prefilter and loads the shadow history once the question loop starts.
    func installJev() {
        guard CockpitJev.shared.isAvailable, let orchestration, orchestration.triage == nil else { return }
        orchestration.triage = CockpitJevTriage { sessionID in
            guard let session = workspaceSessions.first(where: { $0.id == sessionID }) else { return nil }
            let screen = runtimeStore.runtime(for: sessionID)?.lifecycle.liveScreenText ?? ""
            let tail = screen.split(separator: "\n", omittingEmptySubsequences: false).suffix(40)
            return .init(
                project: session.project, screenTail: tail.joined(separator: "\n"),
                contract: CockpitWorkerLinks.shared.links[sessionID]?.contract,
            )
        }
        Task { await CockpitJev.shared.loadHistory() }
    }
}

extension CockpitRootView {
    /// The user's typed answer as ground truth: who answered, and what kind of answer it took.
    func settleJev(_ question: CockpitQuestion, answer: String) {
        guard let records = CockpitJev.shared.cache[jevKey(for: question)] else { return }
        if let responder = records[.responder] {
            CockpitJev.shared.settle(responder, outcome: DecisionCatalog.Responder.user.rawValue)
        }
        if let kind = records[.questionKind] {
            CockpitJev.shared.settle(kind, outcome: Self.answerKind(answer, question: question))
        }
    }

    /// The user's pressed option as ground truth for an approval verdict.
    func settleJev(_ question: CockpitQuestion, choice: TerminalChoice) {
        guard let record = CockpitJev.shared.cache[jevKey(for: question)]?[.approval] else { return }
        let approves = choice.number == 1 && OrchestrationYoloPolicy.isAgreement(choice.label)
        CockpitJev.shared.settle(record, outcome: approves ? ApprovalVerdict.approve : ApprovalVerdict.hold)
    }

    static func answerKind(_ answer: String, question: CockpitQuestion) -> String {
        let lowered = answer.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if yesNoAnswers.contains(lowered) {
            return DecisionCatalog.QuestionKind.yesNo.rawValue
        }
        let options = question.textChoices.flatMap { [$0.key, $0.label, $0.answer].map { $0.lowercased() } }
        if options.contains(lowered) || lowered.count <= 2 {
            return DecisionCatalog.QuestionKind.choice.rawValue
        }
        return DecisionCatalog.QuestionKind.open.rawValue
    }

    private static let yesNoAnswers: Set<String> = [
        "ja", "nein", "yes", "no", "y", "n", "j", "ok", "okay", "klar", "gerne", "mach", "mach das", "go",
        "passt", "weiter", "stimmt", "nicht", "lieber nicht", "sure", "yep", "nope",
    ]
}
