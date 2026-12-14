import CoreDomain
import Diagnostics
import Foundation

/// One situation to put to the decision model; its sites' questions travel in one call.
struct DecisionRequest: Sendable {
    let sites: [DecisionSite]
    let project: String
    let sessionID: SessionID?
    let state: DecisionState
    /// What today's deterministic logic decided per site, for the shadow comparison.
    var baselines: [DecisionSite: String] = [:]
}

/// The only way the Cockpit reaches the decision model: redacts secrets, enforces the daily call and spend
/// limits in code, bundles the site's questions into one call and logs every verdict. Never on the main
/// thread; any failure returns nil and the caller keeps today's behaviour.
actor CockpitDecisionDesk {
    private let service: any DecisionService
    private let log: (any DecisionLogging)?
    private let redactor = SensitiveValueRedactor()
    private var day = Calendar.current.startOfDay(for: Date())
    private(set) var callsToday = 0
    private(set) var spendToday = 0.0
    private var loadedUsageDay: Date?
    private var usageLoadTask: Task<[DecisionUsageAttempt], Never>?
    private var isConsulting = false
    private var consultWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var consultWaiterOrder: [UUID] = []
    /// The last failure since the last success; nil while Jev answers.
    private(set) var failure: String?
    /// OpenRouter rejected the key (HTTP 401). Unlike a timeout this never heals until the key is
    /// replaced, so the Cockpit says so (25.10.2026: a revoked key failed silently for a day). Only a
    /// successful call clears it; a timeout in between does not start a new rejection episode.
    private(set) var keyRejected = false
    /// The key could not be read at all (nothing stored in this build's keychain); the user enters it once.
    private(set) var keyMissing = false

    init(service: any DecisionService, log: (any DecisionLogging)?) {
        self.service = service
        self.log = log
    }

    func consult(_ request: DecisionRequest, settings: DecisionSettings) async -> [DecisionSite: DecisionRecord] {
        await restoreUsageIfNeeded()
        let sites = request.sites.filter { settings.mode(for: $0, project: request.project) != .off }
        guard !sites.isEmpty else { return [:] }
        guard await acquireConsultSlot() else { return [:] }
        defer { releaseConsultSlot() }
        guard withinLimits(settings) else {
            failure = "limit"
            return [:]
        }
        callsToday += 1
        let attempt = DecisionUsageAttempt()
        await log?.appendUsageAttempt(attempt)
        let state = redacted(request.state)
        let answers: DecisionAnswers
        do {
            answers = try await service.decide(state: state, questions: sites.flatMap(DecisionCatalog.questions(for:)))
        } catch {
            CockpitOrchestrationLog.logger.notice("decision failed: \(String(describing: error), privacy: .public)")
            (failure, keyRejected) = (Self.failureText(error), Self.rejectsKey(error) || keyRejected)
            keyMissing = error as? DecisionServiceError == .missingKey
            return [:]
        }
        (failure, keyRejected, keyMissing) = (nil, false, false)
        await recordCost(answers.costUSD, attemptID: attempt.id)
        var records: [DecisionSite: DecisionRecord] = [:]
        for site in sites {
            guard let verdict = Self.verdict(site, answers, threshold: settings.threshold(for: site)) else { continue }
            let names = Set(DecisionCatalog.questions(for: site).map(\.name))
            let record = DecisionRecord(
                attemptID: attempt.id, site: site, project: request.project,
                sessionID: request.sessionID?.rawValue.uuidString,
                mode: settings.mode(for: site, project: request.project), verdict: verdict.option,
                confidence: verdict.confidence, answers: answers.answers.filter { names.contains($0.key) },
                costUSD: answers.costUSD / Double(sites.count), latency: answers.latency, model: answers.model,
                baseline: request.baselines[site], excerpt: String(state.screenTail.suffix(240)),
            )
            await log?.append(record)
            records[site] = record
        }
        return records
    }

    private func recordCost(_ costUSD: Double, attemptID: UUID) async {
        let reportedCost = max(costUSD, 0)
        spendToday += reportedCost
        await log?.reportUsageCost(id: attemptID, costUSD: reportedCost)
    }

    func settle(_ id: UUID, outcome: String, at: Date = Date()) async {
        await log?.settle(id: id, outcome: outcome, at: at)
    }

    func settle(_ id: UUID, outcome: String, source: DecisionOutcomeSource, at: Date) async throws {
        guard let evidenceLog = log as? any DecisionEvidenceLogging else {
            throw CockpitJevEvidenceError.loggerUnavailable
        }
        await evidenceLog.settle(id: id, outcome: outcome, source: source, at: at)
    }

    func recordEffect(_ id: UUID, effect: DecisionEffect) async throws {
        guard let evidenceLog = log as? any DecisionEvidenceLogging else {
            throw CockpitJevEvidenceError.loggerUnavailable
        }
        await evidenceLog.recordEffect(id: id, effect: effect)
    }

    func records(since: Date) async -> [DecisionRecord] {
        await log?.records(since: since) ?? []
    }

    func dailyUsage() async -> (calls: Int, spendUSD: Double) {
        await restoreUsageIfNeeded()
        return (callsToday, spendToday)
    }

    func restoreUsageIfNeeded() async {
        let today = Calendar.current.startOfDay(for: Date())
        guard loadedUsageDay != today else { return }
        let attempts: [DecisionUsageAttempt]
        if let usageLoadTask {
            attempts = await usageLoadTask.value
        } else {
            let log = log
            let task = Task { await log?.usageAttempts(since: today) ?? [] }
            usageLoadTask = task
            attempts = await task.value
        }
        guard loadedUsageDay != today else { return }
        guard Calendar.current.startOfDay(for: Date()) == today else { return }
        day = today
        callsToday = attempts.count
        spendToday = attempts.reduce(0) { $0 + max($1.reportedCostUSD ?? 0, 0) }
        loadedUsageDay = today
        usageLoadTask = nil
    }

    private func acquireConsultSlot() async -> Bool {
        guard !Task.isCancelled else { return false }
        guard isConsulting else {
            isConsulting = true
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    consultWaiters[id] = continuation
                    consultWaiterOrder.append(id)
                }
            }
        } onCancel: {
            Task { await self.cancelConsultWaiter(id) }
        }
    }

    private func cancelConsultWaiter(_ id: UUID) {
        consultWaiterOrder.removeAll { $0 == id }
        consultWaiters.removeValue(forKey: id)?.resume(returning: false)
    }

    private func releaseConsultSlot() {
        guard let id = consultWaiterOrder.first,
              let continuation = consultWaiters.removeValue(forKey: id)
        else {
            isConsulting = false
            return
        }
        consultWaiterOrder.removeFirst()
        continuation.resume(returning: true)
    }

    private func withinLimits(_ settings: DecisionSettings) -> Bool {
        let today = Calendar.current.startOfDay(for: Date())
        if today != day {
            day = today
            callsToday = 0
            spendToday = 0
            loadedUsageDay = today
        }
        return callsToday < settings.effectiveCallLimit && spendToday < settings.effectiveSpendLimitUSD
    }

    private func redacted(_ state: DecisionState) -> DecisionState {
        DecisionState(
            goal: redact(state.goal), screenTail: redact(state.screenTail),
            lastMessage: redact(state.lastMessage), contract: state.contract.map(redact),
        )
    }

    /// The shared redaction plus secrets written in prose ("password: hunter2").
    func redact(_ text: String) -> String {
        redactor.redact(text).replacingOccurrences(
            of: #"(?i)\b(password|passwort|kennwort|token|secret|api[_ -]?key|pin)\b(\s*[:=]\s*)\S+"#,
            with: "$1$2<redacted>", options: .regularExpression,
        )
    }

    /// The site's primary verdict. An approval is only "approve" when both answers clear the threshold.
    static func verdict(_ site: DecisionSite, _ answers: DecisionAnswers, threshold: Double)
        -> (option: String, confidence: Double)? {
        switch site {
        case .questionKind:
            answers[DecisionCatalog.questionKind.name]
                .flatMap { answer in answer.choice.map { ($0, answer.confidence) } }
        case .sessionState:
            answers[DecisionCatalog.sessionState.name]
                .flatMap { answer in answer.choice.map { ($0, answer.confidence) } }
        case .responder:
            answers[DecisionCatalog.responder.name].flatMap { answer in answer.choice.map { ($0, answer.confidence) } }
        case .turnEnd:
            answers[DecisionCatalog.turnEnd.name].flatMap { answer in answer.choice.map { ($0, answer.confidence) } }
        case .approval:
            approvalVerdict(answers, threshold: threshold)
        case .sessionStart:
            answers[DecisionCatalog.planStart.name].flatMap { answer in answer.choice.map { ($0, answer.confidence) } }
        }
    }

    private static func approvalVerdict(_ answers: DecisionAnswers, threshold: Double)
        -> (option: String, confidence: Double)? {
        guard let reversible = answers[DecisionCatalog.reversible.name]?.probability,
              let serves = answers[DecisionCatalog.servesGoal.name]?.probability
        else { return nil }
        let weakest = min(reversible, serves)
        return (weakest >= threshold ? ApprovalVerdict.approve : ApprovalVerdict.hold, weakest)
    }
}

enum ApprovalVerdict {
    static let approve = "approve"
    static let hold = "hold"
}

extension CockpitDecisionDesk {
    /// OpenRouter answers an invalid or revoked key with 401; a 403 means a moderation, guardrail or
    /// budget block (openrouter.ai/docs/api-reference/errors), which a new key would not fix.
    static func rejectsKey(_ error: any Error) -> Bool {
        error as? DecisionServiceError == .transport("HTTP 401")
    }

    static var missingKeyText: String {
        String(
            localized: "Jev braucht den OpenRouter-Schlüssel: einmal neu eintragen beim Konto „Jev · OpenRouter“",
            bundle: .main,
        )
    }

    /// The status line: a rejected key names its fix (same wording as the account status check);
    /// other failures keep their technical form.
    static func failureText(_ error: any Error) -> String {
        if error as? DecisionServiceError == .missingKey {
            return missingKeyText
        }
        guard rejectsKey(error), case let .transport(status) = error as? DecisionServiceError else {
            return String(describing: error)
        }
        return String(
            localized: """
            OpenRouter lehnt den Schlüssel ab (\(status)): ungültig oder widerrufen. \
            Neuen Schlüssel beim Konto „Jev · OpenRouter“ eintragen
            """,
            bundle: .main,
        )
    }
}
