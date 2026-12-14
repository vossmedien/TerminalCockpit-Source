import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation

/// A Claude worker's brief that went `unknown` (restart or stall during its send) while its
/// transcript shows no such message. Build 1614: two delegations stood "started" for over two hours
/// without their brief. Such a brief goes back to waiting once; one still missing after that is
/// sent once more in a fresh session of its tile (`CockpitFreshSessionBriefs`), then shown as a failed start.
///
/// A brief marked `submitted` is no proof either: that phase only means the input line looked empty
/// after Return. A Claude still starting up dropped the whole paste that way, and the brief stayed
/// `submitted` for good while the worker sat ready without it (69997e25, 725b9ab8; TC#101). After
/// `submittedSettle` such a brief takes the same path, once, and only if no prompt at all reached the
/// tile since: a brief that arrived late or in pieces is never sent twice.
///
/// A resend needs proof that the first send never reached Claude: no `ClaudePromptAcknowledgement`
/// from a hook that writes them (it fires within a second, also for a prompt queued behind a turn)
/// and no user record, queued command or enqueue in the whole transcript. Without such a hook the
/// brief is shown to the user instead of being sent again, so a late transcript never doubles it.
@MainActor
enum CockpitUndeliveredBriefs {
    /// The transcript can trail a paste and its Return by seconds; this long without a record is unsent.
    static let settle: TimeInterval = 120
    /// A Claude still starting up took an early brief in up to two minutes late (f4bc7d9f: 108 s).
    static let submittedSettle: TimeInterval = 5 * 60
    /// Arrived (receipt, queued prompt) but still without a record this long after the send: shown to the
    /// user instead of waiting unseen, never sent again.
    static let waitLimit: TimeInterval = 15 * 60
    /// Briefs already shown to the user, kept across app starts: an in-memory set repeated the same
    /// weeks-old notices after every restart (30.10.2026). Ceiling: one ID per lost brief, never pruned.
    static let noticedKey = "cockpit.undelivered-briefs.noticed.v1"
    static var noticed: Set<String> {
        get { Set(UserDefaults.cockpit.stringArray(forKey: noticedKey) ?? []) }
        set { UserDefaults.cockpit.set(newValue.sorted(), forKey: noticedKey) }
    }

    /// Briefs proven never taken in even after their one redelivery: a failed start whose requester is
    /// told (`CockpitReportFollowUp.briefLost`). Kept across app starts like `noticed`, one ID per loss.
    static let lostKey = "cockpit.undelivered-briefs.lost.v1"
    static var lost: Set<String> {
        get { Set(UserDefaults.cockpit.stringArray(forKey: lostKey) ?? []) }
        set { UserDefaults.cockpit.set(newValue.sorted(), forKey: lostKey) }
    }

    enum Decision: Equatable {
        case wait, redeliver, notice
    }

    static func decision(_ receipt: NativeInstructionReceipt, now: Date) -> Decision {
        guard !receipt.isHeldPeerBrief else { return .wait }
        let wait: TimeInterval? = switch receipt.phase {
        case .unknown: settle
        case .submitted: submittedSettle
        default: nil
        }
        guard let wait, NativeInstructionReceipt.firstBriefScopes.contains(receipt.authorizationScope ?? ""),
              receipt.target.engineIdentifier == "claude", let sendingAt = receipt.sendingAt,
              now.timeIntervalSince(sendingAt) >= wait else { return .wait }
        // A submitted brief turns `unknown` first; the same rule then allows its one redelivery.
        let first = receipt.goalRequest == nil && receipt.nativeTurnID == nil && receipt.unsentRedeliveryAt == nil
        return (receipt.phase == .unknown ? receipt.canRedeliverUnsentBrief : first) ? .redeliver : .notice
    }

    /// Where Claude's hook reports and prompt receipts lie; tests use their own folder.
    static var hookDirectory = ClaudeUsageBridge.directory

    enum Resolution: Equatable {
        /// Claude took the brief in: its transcript record, by which its result is read.
        case accept(turnID: String)
        /// Arrived (hook receipt, queued prompt) or unreadable without a record to bind; a later pass decides.
        case wait
        /// Proven never submitted: back to its queue, once.
        case redeliver
        /// Not proven either way: shown to the user, never sent again.
        case notice
    }

    /// What the last scan of a brief's receipt log and transcript found. Both files only grow (the log
    /// is trimmed now and then), so while their size and date stay, a waiting or shown brief costs two
    /// stats per pass instead of a read of its whole transcript.
    struct Scan: Equatable, Sendable {
        let since: Date
        let files: [ClaudeFileStamp?]
        let acknowledgement: ClaudePromptAcknowledgement?
        /// The hook recorded some prompt since the send, whatever its text, or the transcript holds part of
        /// the brief: either way something reached Claude, so a resend could double it.
        let anyPrompt: Bool
        let presence: ClaudeTranscript.UserRecordPresence
        var heldNotice = false
    }

    static var scans: [String: Scan] = [:]

    /// The receipt log and the whole transcript, read off the main thread unless both are unchanged since
    /// this brief's last scan.
    static func scan(
        _ text: String, intentID: String, transcript url: URL, tile: UUID, since: Date,
    ) async -> Scan {
        let previous = scans[intentID], directory = hookDirectory
        let log = ClaudePromptAcknowledgement.fileURL(forTile: tile, directory: directory)
        let scan = await Task.detached(priority: .utility) {
            let files = [ClaudeFileStamp.of(url), ClaudeFileStamp.of(log)]
            if let previous, previous.since == since, previous.files == files {
                return previous
            }
            var part = false
            let presence = ClaudeTranscript.userRecordPresence(in: url, since: since) {
                if ClaudeInstructionRecord.proves($0, sent: text) || ClaudeInstructionRecord.carries($0, brief: text) {
                    return true
                }
                part = part || ClaudeInstructionRecord.holdsPart($0, of: text)
                return false
            }
            return Scan(
                since: since, files: files,
                acknowledgement: ClaudePromptAcknowledgement.find(text, tile: tile, since: since, directory: directory),
                anyPrompt: part || ClaudePromptAcknowledgement.any(tile: tile, since: since, directory: directory),
                presence: presence,
                heldNotice: ClaudePeerTranscript.containsHeldNotice(in: url, since: since),
            )
        }.value
        scans[intentID] = scan
        return scan
    }

    /// A redelivery only on proof that nothing arrived, so a late transcript never doubles a brief.
    /// `otherPrompt`: any prompt the hook saw since the send (a mangled paste, a note) leaves it unproven.
    static func resolution(
        acknowledgement: ClaudePromptAcknowledgement?, presence: ClaudeTranscript.UserRecordPresence?,
        hookAcknowledgesPrompts: Bool, otherPrompt: Bool = false, heldNotice: Bool = false,
    ) -> Resolution {
        switch presence {
        case let .present(recordID?): .accept(turnID: recordID)
        case nil, .unreadable, .present(recordID: nil): .wait
        // Arrived: its record binds the turn on a later pass.
        case .absent where acknowledgement != nil || heldNotice: .wait
        case .absent: hookAcknowledgesPrompts && !otherPrompt ? .redeliver : .notice
        }
    }
}

extension CockpitRootView {
    /// Called only after the reconciliation's transcript tail found nothing proving the brief.
    func recoverUndeliveredBrief(
        _ record: NativeInstructionRecord,
        session: WorkspaceSession,
        now: Date = Date(),
    ) async {
        let decision = CockpitUndeliveredBriefs.decision(record.receipt, now: now)
        guard decision != .wait else { return }
        // Also after its one redelivery: a brief that arrived late or queued is taken, not reported lost.
        var resolution = CockpitUndeliveredBriefs.Resolution.notice
        if let threadID = session.threadID, let conversation = UUID(uuidString: threadID),
           let since = record.receipt.sendingAt {
            resolution = await Self.briefResolution(
                record, session: session, conversation: conversation, since: since,
            )
        }
        await applyBriefResolution(resolution, decision: decision, receipt: record.receipt, session: session, now: now)
    }

    private func noticeUndeliveredBrief(_ intentID: String, session: WorkspaceSession, reason: String) {
        guard CockpitUndeliveredBriefs.noticed.insert(intentID).inserted else { return }
        CockpitOrchestrationLog.logger.error(
            "brief \(intentID, privacy: .public) still not delivered \(reason, privacy: .public)",
        )
        CockpitSessionNotices.post(.init(
            kind: .replyFailed,
            title: String(localized: "\(session.project): Auftrag nicht zugestellt", bundle: .main),
            body: String(
                localized: "\(session.session) läuft, hat seinen Starttext aber nie erhalten.",
                bundle: .main,
            ),
        ), sessionID: session.id)
    }

    /// Its one redelivery. A brief typed but never taken in first becomes the unclear outcome it really was.
    private func redeliverBrief(_ receipt: NativeInstructionReceipt) async throws {
        let intentID = receipt.intentID, journal = NativeInstructionJournal.shared
        CockpitUndeliveredBriefs.scans[intentID] = nil
        CockpitOrchestrationLog.logger.notice(
            "brief \(intentID, privacy: .public) neither acknowledged nor in the transcript; queued once more",
        )
        let unsent = receipt.phase == .submitted ? try await journal.transition(
            intentID, to: .unknown, detail: "Eingegeben, aber von Claude weder quittiert noch aufgezeichnet.",
            expectedReceipt: receipt,
        ) : receipt
        try await journal.returnUnsent(
            intentID, expected: unsent, redelivery: true,
            detail: "Starttext weder quittiert noch im Transkript; einmal erneut eingereiht.",
        )
    }

    private func applyBriefResolution(
        _ resolution: CockpitUndeliveredBriefs.Resolution, decision: CockpitUndeliveredBriefs.Decision,
        receipt: NativeInstructionReceipt, session: WorkspaceSession, now: Date,
    ) async {
        let intentID = receipt.intentID, journal = NativeInstructionJournal.shared
        do {
            switch resolution {
            case let .accept(turnID):
                CockpitUndeliveredBriefs.scans[intentID] = nil
                try await journal.transition(
                    intentID, to: .accepted, detail: "Die native Session hat die Eingabe angenommen.",
                    observedThreadID: session.threadID, nativeTurnID: turnID, expectedReceipt: receipt,
                )
            case .wait:
                // Held peer briefs stay until approved in the tile or retired when the tile exits/restarts.
                if receipt.isHeldPeerBrief {
                    return
                }
                // A brief queued behind a long turn is taken in only when that turn ends.
                guard let sendingAt = receipt.sendingAt,
                      now.timeIntervalSince(sendingAt) >= CockpitUndeliveredBriefs.waitLimit,
                      !Self.claudeTurnRuns(session) else { return }
                noticeUndeliveredBrief(intentID, session: session, reason: "although it arrived: no record to bind")
            case .redeliver where decision == .redeliver:
                try await redeliverBrief(receipt)
            case .redeliver, .notice:
                // Proven absent after its one redelivery: once more in a fresh session, then a failed start.
                if resolution == .redeliver, await redeliverInFreshSession(receipt, session: session) {
                    return
                }
                if resolution == .redeliver {
                    CockpitUndeliveredBriefs.lost.insert(intentID)
                }
                noticeUndeliveredBrief(
                    intentID,
                    session: session,
                    reason: decision == .redeliver
                        ? "unproven: no prompt receipts or another prompt since" : "after its one redelivery",
                )
            }
        } catch {
            CockpitOrchestrationLog.logger.error(
                "brief \(intentID, privacy: .public) recovery refused: \(String(describing: error), privacy: .public)",
            )
        }
    }

    /// Claude Code's hook receipt (`ClaudePromptAcknowledgement`) and the whole transcript, not the
    /// reconciliation's 300 KB tail: a brief opens the conversation and leaves the tail once the worker
    /// writes more.
    private static func briefResolution(
        _ record: NativeInstructionRecord, session: WorkspaceSession, conversation: UUID, since: Date,
    ) async -> CockpitUndeliveredBriefs.Resolution {
        // Wherever it lies: a missing receipt (Claude may cancel the hook under load) leaves the transcript
        // as the only proof, and one in a former worktree's folder must not read as absent.
        let directory = URL(fileURLWithPath: session.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        let found = await Task.detached(priority: .utility) {
            ClaudeTranscriptStore.locations(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
            )
        }.value
        // One conversation in several folders: which file holds the brief is not provable, so never resend.
        guard found.count <= 1 else { return .notice }
        let url = found.first ?? ClaudeTranscriptStore.transcriptURL(
            sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
        )
        let scan = await CockpitUndeliveredBriefs.scan(
            record.text, intentID: record.receipt.intentID, transcript: url, tile: session.id.rawValue, since: since,
        )
        return CockpitUndeliveredBriefs.resolution(
            acknowledgement: scan.acknowledgement, presence: scan.presence,
            hookAcknowledgesPrompts: claudeHookAcknowledgesPrompts(session, since: since),
            otherPrompt: scan.anyPrompt, heldNotice: scan.heldNotice,
        )
    }

    /// Only a tile whose hook writes receipts proves a missing one, and only if that script already ran
    /// when the brief was sent: an earlier script wrote none.
    static func claudeHookAcknowledgesPrompts(_ session: WorkspaceSession, since: Date) -> Bool {
        let directory = CockpitUndeliveredBriefs.hookDirectory
        guard let installed = ClaudeHookState.scriptDate(directory: directory), installed <= since else {
            return false
        }
        return ClaudeHookState.read(tile: session.id.rawValue, directory: directory)?.acknowledgesPrompts == true
    }

    /// The tile's Claude is in a turn or asks for a permission, as its hook last reported.
    static func claudeTurnRuns(_ session: WorkspaceSession) -> Bool {
        let activity = ClaudeHookState.read(
            tile: session.id.rawValue,
            directory: CockpitUndeliveredBriefs.hookDirectory,
        )?
            .activity
        return activity == .working || activity == .blocked
    }
}
