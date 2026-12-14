import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import SessionFeature

/// Why a queued native instruction is not typed yet. The delivery loop retries every cycle, so
/// each session logs a reason only when it changes; a held brief is otherwise invisible.
@MainActor
enum NativeInputHolds {
    private static var last: [SessionID: String] = [:]

    static func note(_ session: SessionID, _ reason: String) {
        guard last[session] != reason else { return }
        last[session] = reason
        CockpitOrchestrationLog.logger.notice(
            "native input held session=\(session.rawValue.uuidString, privacy: .public): \(reason, privacy: .public)",
        )
    }
}

/// A worker's first brief that stays held is said where its requester reads the delegation: the
/// receipt's `attention`, which `cockpit_delegation_status` and `cockpit_tasks` show as `stalled`
/// (TC#67: seven briefs waited unseen). Nothing is typed because of it; the brief goes in as soon as
/// the tile is shown ready, and the notice leaves the receipt with it.
@MainActor
enum FirstBriefHolds {
    static let intentPrefix = "worker-handoff:"
    /// A start takes about ten seconds until the brief is typed; a slow one stays well under this.
    static let grace: TimeInterval = 90
    static let notice = "Erstauftrag wird gehalten"

    /// Since when each first brief is held and whether its receipt was looked at, by delegation;
    /// forgotten once it is typed. The receipt is read once per hold, not every delivery cycle.
    private static var holds: [String: (since: Date, noted: Bool)] = [:]

    static func delegationID(_ record: NativeInstructionRecord) -> String? {
        let intent = record.receipt.intentID
        return intent.hasPrefix(intentPrefix) ? String(intent.dropFirst(intentPrefix.count)) : nil
    }

    /// `statusLineDrawn` is nil where the status line is not the evidence (a tile in view, Codex);
    /// `draft` is the length of a composer draft that holds the brief, named instead of a dialog (TC#211).
    static func reason(statusLineDrawn: Bool?, draft: Int? = nil) -> String {
        let cause = if let draft {
            "im Eingabefeld der Kachel steht ein Entwurf (\(draft) Zeichen), der nicht von diesem Auftrag stammt; "
                + "hat dort niemand getippt, wird er nach \(Int(draftDeadline)) s geleert und der Auftrag neu "
                + "zugestellt"
        } else if statusLineDrawn == false {
            "Claude hat seit dem Start keine Statuszeile gemeldet, die Bereitschaft der Kachel außerhalb des "
                + "Sichtbereichs ist nicht belegt"
        } else {
            "die Eingabe der Kachel ist nicht bereit (offener Dialog oder laufende Arbeit)"
        }
        return "\(notice): seit über \(Int(grace)) s nicht zugestellt, \(cause). Es wird nichts blind getippt; "
            + "bleibt es dabei, die Session stoppen und den Auftrag neu vergeben."
    }

    /// TC#211, 3.12.2026: a draft of another shape than this brief's paste marker (347 characters,
    /// `own=false`) held four first briefs for 18–25 min. In a tile nobody typed in it is nobody's text:
    /// this long after it was first seen the composer is emptied once and the next pass types the brief.
    /// A draft from any manual input (keys, paste, drop, dictation) or the Cockpit's own unconfirmed text
    /// stays and keeps holding the brief; the requester is told either way.
    static let draftDeadline: TimeInterval = 180
    /// When each held brief first met a draft, and the briefs whose draft was emptied in this run.
    private static var draftSince: [String: Date] = [:]
    private static var endedDraftHolds: Set<String> = [], draftNoted: Set<String> = []
    /// Delegations whose requester heard of the hold in this run (`owesOwnerNotice`).
    private static var told: Set<String> = []

    /// True once per brief: a draft nobody typed has held it past `draftDeadline`.
    static func endsDraftHold(_ delegation: String, typed: Bool, now: Date = Date()) -> Bool {
        guard !typed, let since = draftSince[delegation], now.timeIntervalSince(since) >= draftDeadline
        else { return false }
        return endedDraftHolds.insert(delegation).inserted
    }

    static func clearForeignDraft(
        _ delegation: String, session: SessionID, lifecycle: TerminalLifecycleController,
    ) {
        // Every manual input raises the generation, a drop or dictation too; unknown counts as typed.
        let typed = lifecycle.lastUserKeystroke != nil || lifecycle.userInputGeneration != 0
        guard ClaudeUnsentMessages.pending[session] == nil, ClaudeUnsentMessages.ownPastes[session] == nil,
              endsDraftHold(delegation, typed: typed) else { return }
        let cleared = lifecycle.performInputEdit(.clearInput)
        CockpitOrchestrationLog.logger.notice(
            "first brief \(intentPrefix + delegation, privacy: .public) foreign draft cleared after hold: \(cleared)",
        )
    }

    /// True once per run for a started delegation whose first brief this run holds and whose receipt says
    /// so; a notice left by an earlier run and the restart wait (`CockpitFirstBriefWait`) are not told here.
    static func owesOwnerNotice(_ receipt: ExternalDelegationReceipt) -> Bool {
        guard receipt.state == .started, receipt.report == nil, holds[receipt.id]?.noted == true,
              isOwnNotice(receipt.attention) else { return false }
        return told.insert(receipt.id).inserted
    }

    /// A first send whose Return Claude dropped while starting leaves the brief collapsed in the composer
    /// ("[Pasted text #1 +40 lines]", 26 characters); its one redelivery then waited on that "draft" for
    /// good while the worker stood ready (TC#124: 45054ad3, 0788401c). Only that redelivery, only the
    /// marker of this very brief and only in a tile nobody typed in empties the composer; the next
    /// delivery pass types the brief again. A draft of any other shape stays and holds the brief.
    /// Cleared once per brief: a marker that stays is the composer's, not something to clear every cycle.
    private static var clearedLeftovers: Set<String> = []

    static func clearOwnLeftover(
        _ draft: String, record: NativeInstructionRecord, lifecycle: TerminalLifecycleController,
    ) {
        guard ownsLeftover(
            draft, text: record.text, redelivery: record.receipt.unsentRedeliveryAt != nil,
            typed: lifecycle.lastUserKeystroke != nil,
        ), clearedLeftovers.insert(record.receipt.intentID).inserted else { return }
        let cleared = lifecycle.performInputEdit(.clearInput)
        CockpitOrchestrationLog.logger.notice(
            "first brief \(record.receipt.intentID, privacy: .public) own leftover paste cleared: \(cleared)",
        )
    }

    nonisolated static func ownsLeftover(_ draft: String, text: String, redelivery: Bool, typed: Bool) -> Bool {
        redelivery && !typed && NativeInstructionOwnPasteProof.isClaudePasteMarker(draft, for: text)
    }

    /// Notes the hold; past the grace period the receipt says so once. True when it was written now.
    @discardableResult
    static func held(
        _ delegation: String, statusLineDrawn: @autoclosure () -> Bool?, draft: Int? = nil, now: Date = Date(),
        inbox: DelegationInbox = .standard,
    ) -> Bool {
        // The deadline counts from when a draft was first seen. A pass without `draft` did not read the
        // composer (input not ready), so it keeps the deadline; an empty composer ends it in `released`.
        if draft != nil, draftSince[delegation] == nil {
            draftSince[delegation] = now
        }
        guard let hold = holds[delegation] else {
            holds[delegation] = (now, false)
            return false
        }
        // A draft that turns up after the notice was written replaces "nicht bereit" with its own reason
        // (a57286b0: input not ready for 91 s, then the draft held the brief).
        let namesDraft = draft != nil && !draftNoted.contains(delegation)
        guard !hold.noted || namesDraft, now.timeIntervalSince(hold.since) >= grace else { return false }
        holds[delegation]?.noted = true
        if draft != nil {
            draftNoted.insert(delegation)
        }
        guard let receipt = inbox.externalReceipt(id: delegation), receipt.state == .started,
              receipt.attention == nil || isOwnNotice(receipt.attention) else { return false }
        inbox.noteWorkerAttention(id: delegation, reason: reason(statusLineDrawn: statusLineDrawn(), draft: draft))
        return true
    }

    /// This hold's notice, not the restart wait's (`CockpitFirstBriefWait`), which shares its prefix.
    private static func isOwnNotice(_ attention: String?) -> Bool {
        guard let attention else { return false }
        return attention.hasPrefix(notice) && !attention.hasPrefix(CockpitFirstBriefWait.notice)
    }

    /// The brief is about to be typed: the hold and its notice end, a notice of another kind stays.
    static func released(_ delegation: String, now: Date = Date(), inbox: DelegationInbox = .standard) {
        holds[delegation] = nil
        draftSince[delegation] = nil
        draftNoted.remove(delegation)
        guard var receipt = inbox.externalReceipt(id: delegation), receipt.state == .started,
              receipt.attention?.hasPrefix(notice) == true else { return }
        receipt.attention = nil
        receipt.updatedAt = now
        try? inbox.save(receipt)
    }
}

extension CockpitRootView {
    /// The tile's terminal once it may take this instruction; otherwise the reason is logged.
    func nativeInputLifecycle(
        _ record: NativeInstructionRecord, session: WorkspaceSession,
    ) async -> TerminalLifecycleController? {
        guard record.receipt.launchPlan == nil || record.receipt.launchState == .bound else {
            NativeInputHolds.note(session.id, "launch not bound")
            return nil
        }
        guard let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle else {
            NativeInputHolds.note(session.id, "no terminal")
            CockpitFirstBriefWait.disconnected(
                record, launchedAt: recoveryDecisionGate.createdAt, after: CockpitFirstBriefWait.reattachGrace,
            )
            return nil
        }
        CockpitFirstBriefWait.connected(record)
        guard await takesQueuedInput(session, lifecycle: lifecycle) else {
            // Sizes and flags only: the screen may hold the user's own text.
            let screen = lifecycle.liveScreenText
            let prompt = screen.split(whereSeparator: \.isNewline)
                .contains { $0.drop { $0 == " " }.first.map { "❯›".contains($0) } == true }
            NativeInputHolds.note(
                session.id, "input not ready (screen \(screen.count) characters, prompt \(prompt), "
                    + "in view \(lifecycle.showsLiveScreen))",
            )
            if let delegation = FirstBriefHolds.delegationID(record) {
                FirstBriefHolds.held(delegation, statusLineDrawn: statusLineDrawn(session, lifecycle: lifecycle))
            }
            return nil
        }
        if let draft = ClaudeInputBox.draft(in: lifecycle.liveInputScreenText) {
            NativeInputHolds.note(session.id, "draft in composer (\(draft.count) characters)")
            if let delegation = FirstBriefHolds.delegationID(record) {
                FirstBriefHolds.held(delegation, statusLineDrawn: nil, draft: draft.count)
                FirstBriefHolds.clearOwnLeftover(draft, record: record, lifecycle: lifecycle)
                FirstBriefHolds.clearForeignDraft(delegation, session: session.id, lifecycle: lifecycle)
            }
            return nil
        }
        if let delegation = FirstBriefHolds.delegationID(record) {
            FirstBriefHolds.released(delegation)
        }
        return lifecycle
    }

    /// Whether a Claude tile out of view drew its status line since its process started; nil where
    /// readiness is judged otherwise (`takesQueuedInput`).
    private func statusLineDrawn(_ session: WorkspaceSession, lifecycle: TerminalLifecycleController) -> Bool? {
        guard session.isClaudeSession, !lifecycle.showsLiveScreen,
              !ClaudeAccountsController.shared.isAPI(session.accountID),
              let pid = lifecycle.processIdentifier, let started = ProcessAncestry.startDate(of: pid)
        else { return nil }
        return (ClaudeUsageBridge.statusLineDate(forTile: session.id.rawValue) ?? .distantPast) > started
    }
}
