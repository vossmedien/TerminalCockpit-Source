import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation

/// A Claude worker's first brief goes over the tile's own channel like a report (ADR 0027, TC#211):
/// typed, it waited behind drafts in tiles nobody looked at and four briefs never arrived (3.12.2026).
/// The channel needs the tile's socket and Claude's prompt, shown by a status line drawn for this
/// conversation since the process started; until then the brief waits, untyped. Past `wait` without
/// both, or when the inbox refused, it is typed as before, and its requester is told once why.
enum NativeBriefChannel {
    /// From the process start. A start under load drew its status line within a minute.
    static let wait: TimeInterval = 120
    /// How long a sent brief may take to show in the transcript: a ready tile writes it within a
    /// second, and a brief unproven here could only be sent once more by the brief recovery.
    static let confirmation: Duration = .seconds(120)

    enum Step: Equatable {
        case send
        case wait
        case type(reason: String)
    }

    /// The scopes of a bound `cockpit_delegate` start: via the orchestrator (`worker-handoff`) or from a
    /// project lead (`autonomous-worker`; journey 2051 found those briefs typed). A companion, scheduled or
    /// lead start keeps its own lane.
    static let scopes = NativeInstructionReceipt.firstBriefScopes

    /// A bound `cockpit_delegate` start (including work packages with `workDraft != nil`).
    static func rides(_ record: NativeInstructionRecord) -> Bool {
        let receipt = record.receipt
        return receipt.launchPlan != nil && receipt.launchState == .bound
            && scopes.contains(receipt.authorizationScope ?? "")
    }

    /// `fellBack`: the brief was told to be typed; it stays on the typed lane, which may have left its
    /// own paste in the composer, so it never goes over the channel as well.
    static func step(
        socket: Bool, ready: Bool, refused: Bool, since: Date, now: Date = Date(), fellBack: Bool = false,
    ) -> Step {
        if fellBack {
            return .type(reason: "")
        }
        if refused {
            return .type(reason: "der Posteingang der Kachel nimmt keine Kanalnachrichten an")
        }
        if socket, ready {
            return .send
        }
        guard now.timeIntervalSince(since) >= wait else { return .wait }
        return .type(reason: socket
            ? "Claude zeigte binnen \(Int(wait)) s nach dem Start keine Bereitschaft (Statuszeile)"
            : "der Kanal der Kachel war binnen \(Int(wait)) s nach dem Start nicht erreichbar")
    }

    static func notice(_ delegation: String, reason: String) -> String {
        "[Cockpit] Auftrag \(delegation): Der Erstauftrag geht nicht über den Sitzungskanal, sondern wird in "
            + "die Eingabe der Kachel getippt, sobald sie frei ist, weil \(reason)."
    }

    /// Briefs whose typing was told, by intent; one notice per brief and app run.
    @MainActor static var told: Set<String> = []
}

extension CockpitRootView {
    /// Peer inputs of the orchestrator, the Cockpit or a note, and a bound worker's first brief. Other
    /// launches stay typed, and so do goal requests: they are Codex-only creates
    /// (`enqueueScheduledGoalRequest`), and Claude's `/goal` is a slash command the socket carries only as
    /// words (ADR 0027, „Grenzen des Socket-Wegs“).
    static func takesNativeChannelAtAnySize(_ record: NativeInstructionRecord) -> Bool {
        record.receipt.target.engineIdentifier == "claude" && record.receipt.phase == .waiting
            && record.senderIdentifier != SessionInputSender.user.rawValue
            && SessionInputSender(rawValue: record.senderIdentifier)?.peerName != nil
            && (record.receipt.launchPlan == nil || NativeBriefChannel.rides(record))
            && record.receipt.goalRequest == nil
    }

    /// The brief's own decision (`NativeBriefChannel.step`); a refused or missing channel after the wait
    /// and one the inbox did not take are typed with a notice to the requester.
    func deliverBriefOverOwnChannel(
        _ record: NativeInstructionRecord, as name: String, tile: ClaudePeerTile, session: WorkspaceSession,
        socket: Bool, refused: Bool,
    ) async throws -> NativeChannelOutcome {
        let since = CockpitProcessAncestryStarts.startDate(of: tile.pid) ?? record.receipt.queuedAt
        let ready = socket ? await briefChannelReady(session, pid: tile.pid) : false
        switch NativeBriefChannel.step(
            socket: socket, ready: ready, refused: refused, since: since,
            fellBack: NativeBriefChannel.told.contains(record.receipt.intentID),
        ) {
        case .send:
            let outcome = try await sendOverOwnChannel(record, as: name, tile: tile, session: session)
            // A declined check leaves the inbox open and the typed lane decides; a closed or refusing
            // channel marked the process (`unsentNativeChannel`, `undeliveredOverChannel`).
            if outcome == .typed, CockpitRefusingInboxes.processes.contains(CockpitRefusingInboxes.key(tile.pid)) {
                await noteTypedBrief(record, reason: "der Kanal der Kachel ihn nicht angenommen hat")
            } else if outcome == .settled, let delegation = FirstBriefHolds.delegationID(record) {
                FirstBriefHolds.released(delegation) // a hold noted by an earlier typed round ends with it
            }
            return outcome
        case .wait:
            NativeInputHolds.note(session.id, "brief waits for the tile's channel (socket \(socket), ready \(ready))")
            return .deferred
        case let .type(reason):
            await noteTypedBrief(record, reason: reason)
            return .typed
        }
    }

    /// Whether Claude in this tile drew its status line for its conversation since `pid` started.
    func briefChannelReady(_ session: WorkspaceSession, pid: Int32) async -> Bool {
        guard let conversation = session.threadID.flatMap(UUID.init(uuidString:)),
              let start = CockpitProcessAncestryStarts.startDate(of: pid) else { return false }
        let tile = session.id.rawValue
        let api = ClaudeAccountsController.shared.isAPI(session.accountID)
        return await Task.detached(priority: .utility) {
            api ? ClaudeUsageBridge.apiConsoleIsReady(
                tile: tile, conversation: conversation, process: pid, startedAt: start,
            ) : ClaudeUsageBridge.currentSessionIDs(drawnAfter: [tile: start])[tile] == conversation
        }.value
    }

    /// The fallback to typing is never silent: the delegation's owner hears why, once per brief.
    func noteTypedBrief(_ record: NativeInstructionRecord, reason: String) async {
        let intentID = record.receipt.intentID
        guard !reason.isEmpty, NativeBriefChannel.told.insert(intentID).inserted else { return }
        CockpitOrchestrationLog.logger.notice(
            "brief \(intentID, privacy: .public) typed, not over the channel: \(reason, privacy: .public)",
        )
        let delegation = FirstBriefHolds.delegationID(record) ?? intentID
        let text = NativeBriefChannel.notice(delegation, reason: reason)
        if let receipt = DelegationInbox.standard.externalReceipt(id: delegation) {
            await notifyDelegationOwner(receipt, text)
        } else {
            await orchestration?.noteInChat(text)
        }
    }
}

/// A new Claude worker's goal goes in as its start argument `/goal <condition>` (TC#211, #268 A): typed, it
/// waited for a free composer like the brief. A peer message carries `/goal` only as words (probe 4.12.2026,
/// Claude Code 2.1.337: no "Goal set"); as the first prompt it runs as the command (ADR 0027). Only a bound
/// `cockpit_delegate` start as `NativeBriefChannel.rides` takes it: leads have no goal, work packages read
/// their result from the turn after their typed brief, and a plan-first start plans first.
enum ClaudeStartGoal {
    /// How `goalFreeFirstMessage` ends a brief with its goal; the plan's digest proves the words.
    static let marker = "\n\nZiel dieser neuen Sitzung:\n"

    static func goal(in record: NativeInstructionRecord) -> String? {
        let receipt = record.receipt
        guard let plan = receipt.launchPlan, plan.providerIdentifier == "claude", plan.planApproval == nil,
              receipt.target.engineIdentifier == "claude",
              NativeBriefChannel.scopes.contains(receipt.authorizationScope ?? ""),
              record.workDraft == nil, record.senderIdentifier == SessionInputSender.orchestrator.rawValue,
              let digest = plan.requestedGoalDigest,
              let range = record.text.range(of: marker, options: .backwards) else { return nil }
        let goal = String(record.text[range.upperBound...])
        guard !goal.isEmpty, !ProjectLeadGoal.isRoleGoal(goal), CockpitRootView.nativeInstructionPayloadDigest(
            payloadIdentity: "worker-goal/v1", text: goal,
        ) == digest else { return nil }
        return goal
    }

    /// The goal of the brief still waiting for this reserved tile, read when its process is launched.
    @MainActor static func goal(
        for tile: SessionID, in records: [String: NativeInstructionRecord] = NativeInstructionJournal.shared.records,
    ) -> String? {
        records.values.first {
            $0.receipt.target.sessionID == tile && $0.receipt.phase == .waiting && $0.receipt.launchPlan != nil
        }.flatMap(goal(in:))
    }

    /// Conversations whose current process carries its goal as argument: never typed into, reported once.
    @MainActor static var carried: Set<UUID> = []
    @MainActor static var told: Set<UUID> = []
    /// What each process's command line ends with, read once per process (key: PID and start).
    @MainActor static var lastArguments: [String: [String]] = [:]

    /// Whether a process started with this goal: its command line ends with `--` and the command. A
    /// resume, a later process or another goal does not; the remote stand-in runs under the remote
    /// command line (`standInArguments`), and the line survives an app restart like the user channel's.
    static func carries(_ command: String, arguments: [String]?) -> Bool {
        guard let arguments, arguments.count >= 2 else { return false }
        return Array(arguments.suffix(2)) == ["--", command]
    }

    @MainActor static func arguments(of pid: Int32) -> [String]? {
        let key = CockpitRefusingInboxes.key(pid)
        if let known = lastArguments[key] {
            return known
        }
        let tail = ClaudeUserChannel.arguments(of: pid).map { Array($0.suffix(2)) }
        lastArguments[key] = tail
        return tail
    }

    static func notice(_ delegation: String, seconds: Int) -> String {
        "[Cockpit] Auftrag \(delegation): Das Ziel der Kachel ist nicht gesetzt. Es ging als Startargument mit, "
            + "doch Claude zeigte binnen \(seconds) s kein „Goal set“. Es wird nicht eingetippt; bitte das Ziel "
            + "mit cockpit_session_goal setzen oder den Worker neu starten."
    }
}

extension CockpitClaudeGoals {
    /// The start argument counts as every command attempt of the process that carries it: the driver only
    /// confirms the goal there and never types `/goal`, also after an app restart. Any other process of the
    /// conversation, or a goal set later, gets the usual driver.
    static func adoptStartArgument(
        _ conversation: UUID, process: Int32?, goal: String, arguments: [String]? = nil, at: Date? = nil,
    ) {
        guard let process, ClaudeStartGoal.carries(
            command(for: goal), arguments: arguments ?? ClaudeStartGoal.arguments(of: process),
        ) else {
            ClaudeStartGoal.carried.remove(conversation)
            return
        }
        ClaudeStartGoal.carried.insert(conversation)
        guard attempt(for: conversation, process: process) == nil else { return }
        commandSent.insert(conversation)
        confirmedGoal.remove(conversation)
        let start = at ?? CockpitProcessAncestryStarts.startDate(of: process) ?? Date()
        commandAttempts[conversation] = .init(count: maximumCommandAttempts, at: start, process: process)
    }
}

extension CockpitRootView {
    /// A start goal without "Goal set" after the confirmation window: the delegation's owner hears it once;
    /// nothing is typed (lead decision 4.12.2026).
    func noteUnsetStartGoal(_ situation: ClaudeGoalSituation, session: WorkspaceSession, conversation: UUID) async {
        guard ClaudeStartGoal.carried.contains(conversation),
              CockpitClaudeGoals.step(situation) == .hold("Goal set never shown"),
              ClaudeStartGoal.told.insert(conversation).inserted else { return }
        let record = NativeInstructionJournal.shared.records.values.first {
            $0.receipt.target.sessionID == session.id && $0.receipt.launchPlan != nil
        }
        let delegation = record.flatMap(FirstBriefHolds.delegationID) ?? session.id.rawValue.uuidString
        CockpitOrchestrationLog.logger.error(
            "start goal unset in \(session.project, privacy: .public), delegation \(delegation, privacy: .public)",
        )
        let text = ClaudeStartGoal.notice(delegation, seconds: Int(CockpitClaudeGoals.confirmation))
        if let receipt = DelegationInbox.standard.externalReceipt(id: delegation) {
            await notifyDelegationOwner(receipt, text)
        } else {
            await orchestration?.noteInChat(text)
        }
    }
}
