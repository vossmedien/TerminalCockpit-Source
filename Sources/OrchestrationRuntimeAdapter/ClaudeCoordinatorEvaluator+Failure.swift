import Foundation
import OrchestrationFeature
import OSLog

/// A run that ended without an answer from the model (exit code set, no assessment). The reason is
/// named by kind, never by the answer text (TC#65: five runs logged only "exit 1 subtype success"
/// and hid "Not logged in", because the app had been started with a foreign HOME).
struct ClaudeCoordinatorRunFailure: LocalizedError, Equatable {
    enum Kind: String, Sendable {
        case notLoggedIn = "not_logged_in"
        case creditBalance = "credit_balance"
        /// Claude Code reported an API error other than a limit.
        case apiError = "api_error"
        /// No readable result at all.
        case processError = "process_error"
    }

    let kind: Kind

    var errorDescription: String? {
        switch kind {
        case .notLoggedIn: String(
                localized: """
                Der Koordinator ist bei seinem Claude-Konto nicht angemeldet. \
                Melde das Konto in der Kontenverwaltung neu an oder wähle ein anderes Koordinator-Konto.
                """, bundle: .main,
            )
        case .creditBalance: String(
                localized: """
                Das Guthaben des Koordinator-Kontos reicht nicht. \
                Lade es auf oder wähle ein anderes Koordinator-Konto.
                """, bundle: .main,
            )
        case .apiError, .processError: String(
                localized: "Der Koordinator-Lauf endete ohne Antwort des Anbieters. Er wird automatisch wiederholt.",
                bundle: .main,
            )
        }
    }
}

extension ClaudeCoordinatorEvaluator {
    /// Consecutive failed runs after which the coordinator pauses with the named reason. Earlier
    /// ones are retried with the next assessment round: one failed start is not a coordinator outage.
    static let pausingRunFailures = 3

    /// A one-shot evaluator (a session summary) has no next round: its first failure is its answer.
    var runFailureLimit: Int {
        requiresSpawnAdmission ? Self.pausingRunFailures : 1
    }

    /// The run's result, or what the controller gets for a failed run.
    func settled(_ output: Data, status: Int32, errorLog: URL) throws -> Decoded {
        do {
            let result = try Self.decodeOrLog(output, status: status, errorLog: errorLog)
            runFailures = 0
            return result
        } catch {
            throw settleRunFailure(error)
        }
    }

    /// `unavailable` (assessed again, no pause) until the failure repeats, then the failure itself,
    /// whose text names reason and next action.
    private func settleRunFailure(_ error: Error) -> Error {
        guard let failure = error as? ClaudeCoordinatorRunFailure else { return error }
        runFailures += 1
        let count = runFailures
        guard count >= runFailureLimit else {
            let kind = failure.kind.rawValue
            Self.log.notice(
                "claude coordinator run failed (\(kind, privacy: .public)), \(count, privacy: .public) in a row: retry",
            )
            return OrchestrationError.unavailable
        }
        return failure
    }

    static func runFailure(_ output: Data) -> ClaudeCoordinatorRunFailure {
        guard let envelope = try? JSONDecoder().decode(ClaudePrintFailure.self, from: output) else {
            return .init(kind: .processError)
        }
        return .init(kind: envelope.kind)
    }

    /// Status, error kind and the tail of stderr; never the prompt or the answer text.
    static func logFailure(status: Int32, output: Data, errorLog: URL) {
        let stderr = (try? String(contentsOf: errorLog, encoding: .utf8)).map { String($0.suffix(300)) } ?? ""
        let summary = failureSummary(status: status, output: output)
        log.error("claude coordinator failed: \(summary, privacy: .public) stderr \(stderr, privacy: .public)")
    }

    static func failureSummary(status: Int32, output: Data) -> String {
        let envelope = try? JSONDecoder().decode(ClaudePrintFailure.self, from: output)
        let failed = status != 0 || envelope?.isError == true
        let kind = failed ? (envelope?.kind ?? .processError).rawValue : "invalid_assessment"
        return "exit \(status) subtype \(envelope?.subtype ?? "-") "
            + "api \(envelope?.apiErrorStatus.map(String.init) ?? "-") "
            + "error \(envelope?.isError.map(String.init) ?? "-") structured \(envelope?.hasStructuredOutput ?? false) "
            + "kind \(kind) terminal \(envelope?.terminalReason ?? "-") "
            + "api_ms \(envelope?.apiDuration.map(String.init) ?? "-") result_chars \(envelope?.resultLength ?? 0) "
            + "bytes \(output.count)"
    }

    /// Claude Code ends some failed runs with exit code 0 and `is_error`.
    static func reportsError(_ output: Data) -> Bool {
        (try? JSONDecoder().decode(ClaudePrintFailure.self, from: output))?.isError == true
    }

    static func isRateLimited(_ data: Data) -> Bool {
        (try? JSONDecoder().decode(ClaudePrintFailure.self, from: data))?.apiErrorStatus == 429
    }
}

/// The failure fields of Claude Code's print envelope. The result text is read only to name its
/// kind and length; it is never kept or logged.
struct ClaudePrintFailure: Decodable {
    let subtype: String?
    let apiErrorStatus: Int?
    let isError: Bool?
    let hasStructuredOutput: Bool
    let terminalReason: String?
    let apiDuration: Int?
    let resultLength: Int
    let kind: ClaudeCoordinatorRunFailure.Kind

    enum CodingKeys: String, CodingKey {
        case subtype, result
        case apiErrorStatus = "api_error_status"
        case isError = "is_error"
        case structuredOutput = "structured_output"
        case terminalReason = "terminal_reason"
        case apiDuration = "duration_api_ms"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        subtype = try? container.decodeIfPresent(String.self, forKey: .subtype)
        apiErrorStatus = try? container.decodeIfPresent(Int.self, forKey: .apiErrorStatus)
        isError = try? container.decodeIfPresent(Bool.self, forKey: .isError)
        hasStructuredOutput = container.contains(.structuredOutput)
            && (try? container.decodeNil(forKey: .structuredOutput)) == false
        terminalReason = try? container.decodeIfPresent(String.self, forKey: .terminalReason)
        apiDuration = try? container.decodeIfPresent(Int.self, forKey: .apiDuration)
        let result = (try? container.decodeIfPresent(String.self, forKey: .result)) ?? ""
        resultLength = result.count
        kind = Self.kind(of: result)
    }

    /// Claude Code's own fixed sentences (2.1.322: "Not logged in · Please run /login").
    private static func kind(of result: String) -> ClaudeCoordinatorRunFailure.Kind {
        let text = result.lowercased()
        if ["not logged in", "/login", "invalid api key", "oauth"].contains(where: text.contains) {
            return .notLoggedIn
        }
        return text.contains("credit balance") ? .creditBalance : .apiError
    }
}

extension ClaudeCoordinatorEvaluator {
    /// TC#155c: a failed, cancelled or timed-out call may leave its session without an answer, or the session
    /// is gone ("No conversation found"), over the context limit or refused: the next call starts a new one.
    func dropSession(_ plan: CoordinatorSessionPlan, after error: Error) {
        guard let key = plan.key, let id = plan.id else { return }
        // Only this run's session: a run that overlapped it may have kept a newer one.
        if sessions[key]?.id == id {
            sessions[key] = nil
        }
        let session = String(id.uuidString.prefix(8)), cancelled = error is CancellationError
        Self.log.notice(
            """
            claude coordinator session \(session, privacy: .public) dropped \
            (\(plan.start.rawValue, privacy: .public), cancelled \(cancelled, privacy: .public))
            """,
        )
    }
}
