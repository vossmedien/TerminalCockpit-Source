import CockpitInboxFeature
import CoreDomain
import Foundation

/// TC#70: a turn the provider refused for lack of credit (DeepSeek's HTTP 402 "Insufficient Balance", an
/// API key's `insufficient_quota`, Claude's "Credit balance is too low") ends the turn like any other, so
/// the tile rested as ready, was asked for its report and refused that too. The refusal blocks the tile
/// (`SessionStatus.outOfCredit`) and is kept per account (`CockpitAccountCreditRefusals`), which every
/// selection reads through `accountOutOfCredit` (ADR 0055 point 21).
extension CockpitRootView {
    /// The session itself was refused for lack of credit on an account with a balance: a Codex tile that
    /// shows the refusal now, or whose refusal episode still holds its account's proof after the screen moved
    /// on (`outOfCreditSessions`, published by the question loop); a Claude tile whose own transcript shows
    /// the refusal while the process-filtered proof of its current account holds. Other sessions of the
    /// account are not blocked by it: they may work or have finished (review TC#70).
    func sessionCreditRefused(_ session: WorkspaceSession) -> Bool {
        guard !session.isOpenCodeSession, accountHasCreditBalance(session.accountID) else { return false }
        if CodexScreenActivity.shared.outOfCreditSessions.contains(session.id) {
            return true
        }
        return !session.isClaudeSession && CodexScreenActivity.shared.presentationCreditRefused(
            for: session, lifecycle: runtimeStore.runtime(for: session.id)?.lifecycle,
        )
    }

    /// What `cockpit_accounts` says of an account without credit: no work until a turn there works again.
    func accountUnusableReason(_ account: AccountID) -> String? {
        guard accountOutOfCredit(account) != nil, let refused = CockpitAccountCreditRefusals.refusedAt(account)
        else { return accountSubscriptionUnusableReason(account) }
        return "Kein Guthaben: Der Anbieter lehnt seit \(refused.ISO8601Format()) Arbeit ab (z. B. HTTP 402). "
            + "Keine neuen Aufträge, bis dort wieder ein Turn gelingt."
    }

    /// The question loop's limit pass, and with it each tile's credit refusal on its account.
    func publishCodexUsageLimits(_ limits: [SessionID: CodexScreenActivity.UsageLimitObservation]) {
        CodexScreenActivity.shared.updateUsageLimits(limits)
        observeCodexCreditRefusals()
    }

    /// Codex-hosted tiles (DeepSeek, OpenAI API keys) mark their account like Claude's transcripts do: the
    /// first sight of a refusal episode is the refusal's date. Only the refused tile clears it, with a turn
    /// that ended there since (another "Worked for" text than at the refusal, nothing running, no refusal
    /// below it): a running turn proves nothing, and a redraw at another width keeps the same text. Without
    /// a refused tile (restart, closed) any tile of the account clears it the same way (`baselines`). Writes
    /// only on change; reads the newest output the question loop took, also one still classified (`newestOutput`,
    /// TC#80).
    func observeCodexCreditRefusals(now: Date = Date()) {
        var since: [SessionID: Date] = [:], episodes = CockpitCreditBlockedWorker.episodes
        var baselines = CockpitCreditBlockedWorker.baselines
        let refusing = Set(workspaceSessions.filter { episodes[$0.id] != nil }.map(\.accountID))
        for session in workspaceSessions where !session.isClaudeSession && !session.isOpenCodeSession
            && accountHasCreditBalance(session.accountID) {
            guard let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle,
                  lifecycle.isRunning else { continue }
            let activity = CodexScreenActivity.shared
            let screen = activity.newestOutput(
                for: session.id, lifecycle: lifecycle, else: activity.projection(for: session.id, lifecycle: lifecycle),
            )
            let line = CockpitCreditBlockedWorker.turnEnd(screen.endLine)
            if screen.creditRefused {
                let start = CockpitCreditBlockedWorker.refusedSince[session.id] ?? now
                since[session.id] = start
                if episodes[session.id] == nil {
                    episodes[session.id] = .some(line)
                }
                CockpitAccountCreditRefusals.observe(
                    account: session.accountID, refusedAt: start, workedAt: nil, since: nil, now: now,
                )
                baselines[session.id] = nil
            } else if let recorded = episodes[session.id] ?? baselines[session.id] {
                guard let line, line != recorded, !screen.working else { continue }
                CockpitAccountCreditRefusals.observe(
                    account: session.accountID, refusedAt: nil, workedAt: now, since: nil, now: now,
                )
                (episodes[session.id], baselines[session.id]) = (nil, nil)
            } else if !refusing.contains(session.accountID), accountOutOfCredit(session.accountID) != nil {
                // The refused tile is gone (app restart, tile closed): any tile there may prove a turn again.
                baselines[session.id] = .some(line)
            }
        }
        CockpitCreditBlockedWorker.refusedSince = since
        publishOutOfCreditSessions(episodes, baselines: baselines)
    }

    /// Episodes end with their account's proof; the sessions still refused are published for the status.
    private func publishOutOfCreditSessions(_ episodes: [SessionID: String?], baselines: [SessionID: String?]) {
        let marked = workspaceSessions.filter { accountOutOfCredit($0.accountID) != nil }
        let claude = ClaudeActivityMonitor.shared.creditRefused
        let markedIDs = Set(marked.map(\.id))
        CockpitCreditBlockedWorker.episodes = episodes.filter { markedIDs.contains($0.key) }
        CockpitCreditBlockedWorker.baselines = baselines.filter { markedIDs.contains($0.key) }
        let refused = Set(marked.filter {
            CockpitCreditBlockedWorker.episodes[$0.id] != nil || ($0.isClaudeSession && claude.contains($0.id))
        }.map(\.id))
        if refused != CodexScreenActivity.shared.outOfCreditSessions {
            CodexScreenActivity.shared.outOfCreditSessions = refused
        }
    }
}

/// TC#70: a worker whose provider refuses every turn for lack of credit cannot report. It is never asked;
/// its requester hears once why, with the account, and the note goes once a turn works there again.
@MainActor
enum CockpitCreditBlockedWorker {
    /// Since when each Codex tile has shown its current credit refusal; one episode keeps its first date.
    static var refusedSince: [SessionID: Date] = [:]
    /// Codex tiles in a refusal episode, with the end-of-turn text they showed then (nil: none on screen).
    static var episodes: [SessionID: String?] = [:]
    /// Tiles on a marked account without a refused tile (after a restart), with the end-of-turn text they
    /// showed when first seen: a later one is the turn that proves the account works again (review TC#70).
    static var baselines: [SessionID: String?] = [:]

    /// "Worked for 3s • 18:40" without the rule Codex pads to the terminal width around it.
    nonisolated static func turnEnd(_ line: Substring?) -> String? {
        guard let line, let start = line.range(of: "Worked for ") else { return nil }
        return String(line[start.lowerBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "─ "))
    }

    nonisolated static var nextStep: String {
        String(
            localized: """
            Nächster Schritt: Der Anbieter lehnt jeden Turn mangels Guthaben ab. Guthaben aufladen oder über \
            „Modell/Anbieter wechseln …“ auf ein anderes Konto wechseln.
            """,
            bundle: .main,
        )
    }

    enum Step: Equatable {
        case none, report(String), clear
    }

    nonisolated static func step(worker: String, refusedAccount: String?, attention: String?) -> Step {
        guard let refusedAccount else {
            return isCreditBlock(attention) ? .clear : .none
        }
        let text = Self.attention(worker: worker, account: refusedAccount)
        return attention == text ? .none : .report(text)
    }

    nonisolated static func attention(worker: String, account: String) -> String {
        "Worker \(worker.prefix(6).uppercased()) ist blockiert: Guthaben leer auf Konto \(account); der Anbieter "
            + "lehnt jeden Turn ab (z. B. HTTP 402 Insufficient Balance). Er kann nicht berichten und wird nicht "
            + "aufgefordert."
    }

    nonisolated static func isCreditBlock(_ attention: String?) -> Bool {
        attention?.contains(" ist blockiert: Guthaben leer auf Konto ") == true
    }
}

extension CockpitRootView {
    /// True while the worker's provider refuses it for lack of credit: no rest and no request to report
    /// (`CockpitReportFollowUp`), but one message to whoever asked.
    func followUpCreditBlock(
        _ receipt: ExternalDelegationReceipt, session: WorkspaceSession, in inbox: DelegationInbox,
    ) async -> Bool {
        // Blocked: refused itself and resting, or resting, stopped or asleep on a marked account, where a
        // request to report could only be refused again. A worker that works on is never called blocked.
        let status = sessionStatus(for: session)
        let blocked = status == .outOfCredit
            || (accountOutOfCredit(session.accountID) != nil && CockpitUnansweredWorkers.rests(status))
        let refused = blocked ? switchAccountAlias(session.accountID) : nil
        if refused != nil {
            CockpitDelegationStates.restingSince[receipt.id] = nil
        }
        let step = CockpitCreditBlockedWorker.step(
            worker: session.id.rawValue.uuidString, refusedAccount: refused, attention: receipt.attention,
        )
        guard step != .none, var updated = inbox.externalReceipt(id: receipt.id), updated.state == .started else {
            return refused != nil
        }
        switch step {
        case .none:
            break
        case .clear:
            updated.attention = nil
            _ = try? inbox.save(updated)
        case let .report(text):
            updated.attention = text
            guard (try? inbox.save(updated)) != nil else { return true }
            CockpitOrchestrationLog.logger.notice(
                "delegation \(receipt.id, privacy: .public) blocked: provider refused for lack of credit",
            )
            await notifyDelegationOwner(
                updated,
                "[Cockpit] Auftrag \(receipt.id): \(text) Nächster Schritt: die Session mit cockpit_runtime_switch "
                    + "auf ein anderes Konto legen oder Guthaben aufladen.",
            )
        }
        return refused != nil
    }
}
