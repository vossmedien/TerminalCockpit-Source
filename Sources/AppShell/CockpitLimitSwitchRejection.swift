import CoreDomain
import Foundation

extension CockpitRootView {
    /// A switch that did not apply is not a success. Until 3.11.2026 the limit switch could report the
    /// episode as handled while the tile stayed on its model and nothing was restarted — a silent
    /// no-op (same provider, same account, another model). The tile now says what happened.
    func recordUnappliedLimitSwitch(
        _ session: WorkspaceSession, choice: CockpitLimitSwitch.Choice,
        outcome: BulkRuntimeControlReceipt.Outcome?,
    ) async {
        let reason = switch outcome {
        case let .failed(message)?, let .unconfirmed(message)?: message
        default: String(localized: "Wechsel nicht ausgeführt.", bundle: .main)
        }
        guard let current = workspaceSessions.first(where: { $0.id == session.id }) else { return }
        replaceWorkspaceSession(current.appendingTranscriptLine(.init(
            text: String(localized: "Wechsel auf \(choice.model) nicht ausgeführt: \(reason)", bundle: .main),
            tone: .warning,
        )))
        await persistSessionsAndTiles()
    }

    /// False while an automatic switch of this session waits after earlier failures on its account.
    /// A switch that did not apply: told, recorded and, when automatic, held off for this target (TC#35).
    /// `true` while the episode stays handled; an emptied target hands on to the next group member.
    func settleUnappliedLimitSwitch(
        _ session: WorkspaceSession, choice: CockpitLimitSwitch.Choice,
        outcome: BulkRuntimeControlReceipt.Outcome?, log: String, early: Bool, manual: Bool,
        nextCandidate: (@MainActor (_ failure: String) -> String?)?,
        authorize: @MainActor @Sendable () -> Bool,
    ) async -> Bool {
        let emptied = !manual && limitSwitchTargetTurnedEmpty(session, choice: choice)
        guard emptied || authorize(), !userPausedGoal(session) else {
            if case .unconfirmed? = outcome {
                return true
            }
            return false
        }
        let next = emptied ? groupTargetAfterCredit(session) : nextCandidate
        reportLimitSwitchFailure(
            session, choice: choice, outcome: outcome, log: log, early: early, nextCandidate: next, manual: manual,
        )
        await recordUnappliedLimitSwitch(session, choice: choice, outcome: outcome)
        if !manual, !emptied {
            recordLimitSwitchBackoff(session, target: choice.accountID, outcome: outcome, log: log)
        }
        return !emptied
    }

    func limitSwitchBackoffAllows(
        _ session: WorkspaceSession, target: AccountID, now: Date = Date(),
    ) -> Bool {
        guard let until = CockpitLimitSwitchBackoff.heldUntil(
            session.id, account: session.accountID, target: target, now: now,
        ) else { return true }
        CockpitOrchestrationLog.logger.debug(
            "limit switch \(session.id.rawValue.uuidString, privacy: .public) waits until \(until, privacy: .public)",
        )
        return false
    }

    /// Records the failure; from the third one on the user hears once per failure that the automatic switch is
    /// held, why, and until when (no repeated banner in between: the next attempt waits at least that long).
    func recordLimitSwitchBackoff(
        _ session: WorkspaceSession, target: AccountID, outcome: BulkRuntimeControlReceipt.Outcome?, log: String,
    ) {
        let reason = switch outcome {
        case let .failed(message)?, let .unconfirmed(message)?: message
        default: String(localized: "Wechsel nicht ausgeführt.", bundle: .main)
        }
        let failure = CockpitLimitSwitchBackoff.record(
            session.id, account: session.accountID, target: target, reason: reason,
        )
        let until = failure.at.addingTimeInterval(CockpitLimitSwitchBackoff.delay(after: failure.count))
        CockpitOrchestrationLog.logger.notice(
            "\(log, privacy: .public) failure \(failure.count) waits until \(until, privacy: .public)",
        )
        guard failure.count >= CockpitLimitSwitchBackoff.heldAfter else { return }
        let time = until.formatted(date: .omitted, time: .shortened)
        postLimitSwitchNotice(session, failure: String(
            localized: "Automatischer Wechsel nach \(failure.count) Fehlschlägen bis \(time) angehalten: \(reason)",
            bundle: .main,
        ))
    }
}
