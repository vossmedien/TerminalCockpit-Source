import ClaudeCLIAdapter
import CoreDomain
import Foundation
import Observation
import ProjectFeature
import ReleaseChannelFeature

/// Whether running Claude Code sessions are in a turn, read from their transcripts off the main
/// thread; Claude has no app-server status like Codex threads.
@MainActor
@Observable
final class ClaudeActivityMonitor {
    static let shared = ClaudeActivityMonitor()

    private(set) var working: Set<SessionID> = []
    /// Sessions stopped at a usage limit; Claude goes on by itself once it resets.
    private(set) var limited: Set<SessionID> = []
    /// Sessions the provider refuses for lack of credit: nothing goes on by itself (ADR 0055 point 21).
    private(set) var creditRefused: Set<SessionID> = []
    /// Sessions whose subscription Claude Code refused (payment past due), with the message it refused (TC#165).
    private(set) var subscriptionRefusals: [SessionID: ClaudeTranscript.SubscriptionRefusal] = [:]
    /// `creditRefused` holds a real read, not just its start value.
    private(set) var hasRead = false
    /// When each limited session's limit resets, as Claude named it; the sidebar says "Limit bis …".
    private(set) var limitResets: [SessionID: Date] = [:]
    /// Sessions whose Claude asks for a permission in the terminal, as its hook reported.
    private(set) var blocked: Set<SessionID> = []
    /// Which report decided each session's state, for "Warum dieser Status?"; a session facts input.
    @ObservationIgnored private(set) var resolutions: [SessionID: ClaudeActivityResolution] = [:] {
        didSet { CockpitSessionFactsInputs.changed(oldValue, resolutions) }
    }

    /// What each session needs from the user, if anything; read in the same pass.
    private(set) var attention: [SessionID: ClaudeAttention] = [:]
    /// Background shells, monitors, subagents and workflow runs per session. Absent while unknown,
    /// i.e. before its transcript was read to the end once, which never counts as "nothing runs".
    /// Without each item's newest event; it changes only when work starts, ends or is named.
    private(set) var work: [SessionID: SessionBackgroundWork] = [:]
    /// The same with every item's newest event, as of the last pass; only the list and the viewer
    /// read it, so a monitor's events redraw nothing else.
    private(set) var details: [SessionID: SessionBackgroundWork] = [:]
    /// The last few things Claude said per session, for the iPhone companion's feed.
    @ObservationIgnored var recentReplies: [SessionID: [ClaudeTranscript.Message]] = [:]
    @ObservationIgnored var replySources: [SessionID: ReplySource] = [:]
    /// When the user last started a turn per session; a waiting answer from a card or the iPhone
    /// is not typed once the question was answered in the tile (duplicate "nein …", 30.09.2026).
    @ObservationIgnored private(set) var latestUserTurn: [SessionID: Date] = [:] {
        didSet { CockpitSessionFactsInputs.changed(oldValue, latestUserTurn) }
    }

    /// When the user last wrote to each session themself (`ClaudeTranscript.userTurnAt`): a
    /// decision the coordinator recorded before it no longer asks.
    private(set) var userTurns: [SessionID: Date] = [:]
    var goalObservations: [SessionID: GoalObservation] = [:]
    @ObservationIgnored var goalReadTimes: [SessionID: Date] = [:]

    struct Target: Sendable {
        let sessionID: SessionID
        let transcriptID: UUID
        let directory: URL
        let configurationDirectory: URL?
        /// When the session's Claude process started; background work from before ended with it.
        var processStart: Date?
        /// For the Jev mode of the session's project.
        var project = ""
        /// The tile's screen, for work only Claude's footer names.
        var screen = ""
        /// The account the tile is bound to, for the account-level credit proof.
        var accountID: AccountID?
        /// Whether that account bills per use: only then does the credit proof keep its marks.
        var billsPerUse = false

        /// What the reads were taken for: the tile's conversation, account folder and process.
        var binding: ReadBinding {
            ReadBinding(
                sessionID: sessionID, transcriptID: transcriptID, directory: directory,
                configurationDirectory: configurationDirectory, processStart: processStart, accountID: accountID,
            )
        }
    }

    /// A pass for callers without a live view of the tiles (fixtures): the given targets count as current.
    func refresh(_ targets: [Target]) async {
        await refresh(targets, current: { targets })
    }

    func refresh(_ targets: [Target], current: @MainActor () -> [Target]) async {
        retainReplySources(targets)
        let (reads, found, hooks, permissions, read) = await Task.detached(priority: .utility) {
            let reads = targets.compactMap { target -> (Target, ClaudeTranscript)? in
                ClaudeTranscript.read(
                    sessionID: target.transcriptID, workingDirectory: target.directory,
                    configurationDirectory: target.configurationDirectory, tailBytes: 200_000,
                ).map { (target, $0) }
            }
            let hooks = Dictionary(targets.compactMap { target in
                ClaudeHookState.read(tile: target.sessionID.rawValue, since: target.processStart)
                    .map { (target.sessionID, $0) }
            }, uniquingKeysWith: { first, _ in first })
            let permissions = Self.pendingPermissions(of: targets)
            let found = Self.backgroundWork(of: targets, now: Date())
            return (reads, found, hooks, permissions, Self.judgedAttention(of: reads, work: found))
        }.value
        guard Self.isCurrent(targets.map(\.binding), live: current().map(\.binding)) else {
            CockpitOrchestrationLog.logger.notice("claude activity pass dropped: a tile was rebound")
            return
        }
        publishActivity(targets, reads: reads, hooks: hooks, permissions: permissions, now: Date())
        publishGoalsAndHangs(reads, now: Date())
        // @Observable reports every assignment; an unchanged pass must not wake the tiles that read it.
        if details != found {
            details = found
        }
        let shapes = found.mapValues(\.withoutEvents)
        if Self.shouldPublishWork(shapes, after: work) {
            work = shapes
        }
        // Only Jev's verdict, which reads main-actor state, is applied here; the rest was judged off it.
        let judged = Dictionary(
            read.map { target, value in
                var attention = value
                CockpitTurnEndJudge.judge(&attention, sessionID: target.sessionID, project: target.project)
                return (target.sessionID, attention)
            },
            uniquingKeysWith: { first, _ in first },
        )
        CockpitTurnEndJudge.update(judged, reads: reads.map { ($0.0.sessionID, $0.1) })
        publishAttention(judged.filter { !$0.value.isEmpty })
        publishTurns(reads)
    }

    private func publishAttention(_ current: [SessionID: ClaudeAttention]) {
        for (sessionID, value) in current where value.dialog != nil && attention[sessionID]?.dialog == nil {
            CockpitOrchestrationLog.logger.notice("claude dialog open in \(sessionID.rawValue, privacy: .public)")
        }
        if current != attention {
            attention = current
        }
    }

    /// The last replies for the iPhone's feed and when the user last started a turn.
    private func publishTurns(_ reads: [(Target, ClaudeTranscript)]) {
        retainReplies(reads)
        noteLatestUserTurns(Dictionary(
            reads.compactMap { target, transcript in
                transcript.messages.last { $0.role == .user }?.date.map { (target.sessionID, $0) }
            },
            uniquingKeysWith: { first, _ in first },
        ))
        let own = Dictionary(
            reads.compactMap { target, transcript in
                transcript.userTurnAt(in: target.sessionID).map { (target.sessionID, $0) }
            },
            uniquingKeysWith: { first, _ in first },
        )
        if own != userTurns {
            userTurns = own
        }
    }

    func noteLatestUserTurns(_ turns: [SessionID: Date]) {
        latestUserTurn = turns
    }

    /// A turn runs by the transcript's records, not by its file date: Claude also writes after a turn.
    /// Hooks first, the transcript where they are silent (see `ClaudeActivityResolution`).
    private func publishActivity(
        _ targets: [Target], reads: [(Target, ClaudeTranscript)], hooks: [SessionID: ClaudeHookState],
        permissions: [SessionID: ClaudePermissionRequest], now: Date,
    ) {
        ClaudePermissionApprovals.shared.publish(permissions)
        let transcripts = Dictionary(reads.map { ($0.0.sessionID, $0.1) }, uniquingKeysWith: { first, _ in first })
        let resolved = Dictionary(targets.map { target in
            let resolution = ClaudeActivityResolution.resolve(
                hook: hooks[target.sessionID], transcript: transcripts[target.sessionID],
                processStart: target.processStart, now: now,
            )
            return (target.sessionID, resolution)
        }, uniquingKeysWith: { first, _ in first })
        resolutions = resolved
        Self.publishAgentSignals(resolved, hooks: hooks, permissions: permissions)
        let busy = Set(resolved.filter(\.value.isWorking).keys)
        if busy != working {
            working = busy
        }
        let waiting = Set(resolved.filter(\.value.isBlocked).keys)
        if waiting != blocked {
            blocked = waiting
        }
        let stopped = Set(reads.filter { $0.1.isUsageLimited(at: now) }.map(\.0.sessionID))
        if stopped != limited {
            limited = stopped
        }
        CockpitAccountCreditRefusals.observe(reads)
        publishSubscriptionRefusals(reads)
        let refused = Set(reads.filter(\.1.creditRefused).map(\.0.sessionID))
        if refused != creditRefused {
            creditRefused = refused
        }
        if !hasRead {
            hasRead = true
        }
        let resets = Dictionary(reads.compactMap { target, transcript in
            stopped.contains(target.sessionID) ? transcript.usageLimitResetsAt.map { (target.sessionID, $0) } : nil
        }, uniquingKeysWith: { first, _ in first })
        if resets != limitResets {
            limitResets = resets
        }
    }

    /// TC#165: each tile's refused subscription, and its account kept unusable until a turn there works.
    private func publishSubscriptionRefusals(_ reads: [(Target, ClaudeTranscript)]) {
        CockpitAccountUsability.observe(reads)
        let subscription = Dictionary(reads.compactMap { target, transcript in
            transcript.subscriptionRefusal.map { (target.sessionID, $0) }
        }, uniquingKeysWith: { first, _ in first })
        if subscription != subscriptionRefusals {
            subscriptionRefusals = subscription
        }
    }

    /// Each tile's open hook request, read in the same off-main pass as its status.
    private nonisolated static func pendingPermissions(of targets: [Target])
        -> [SessionID: ClaudePermissionRequest] {
        let found = ClaudePermissionRequest.pending(tiles: targets.map { ($0.sessionID.rawValue, $0.processStart) })
        return Dictionary(
            targets.compactMap { tile in found[tile.sessionID.rawValue].map { (tile.sessionID, $0) } },
            uniquingKeysWith: { first, _ in first },
        )
    }

    /// Each read's attention, judged off the main thread and once per transcript revision.
    private nonisolated static func judgedAttention(
        of reads: [(Target, ClaudeTranscript)], work: [SessionID: SessionBackgroundWork],
    ) -> [(Target, ClaudeAttention)] {
        let cache = ClaudeAttentionCache.shared
        cache.retain(Set(reads.map(\.0.sessionID)))
        return reads.map { target, transcript in
            (target, cache.attention(for: target, transcript: transcript, work: work[target.sessionID]))
        }
    }

    /// Read through the whole transcript once, then only what it appends; `nil` for a session until then.
    private nonisolated static func backgroundWork(
        of targets: [Target],
        now: Date,
    ) -> [SessionID: SessionBackgroundWork] {
        let pairs = targets.compactMap { target -> (SessionID, SessionBackgroundWork)? in
            let url = ClaudeTranscriptStore.transcriptURL(
                sessionID: target.transcriptID, workingDirectory: target.directory,
                configurationDirectory: target.configurationDirectory,
            )
            let tasks = ClaudeBackgroundWorkReader.shared.read(
                transcript: url, processStart: target.processStart, now: now,
                owner: target.sessionID.rawValue.uuidString,
            )
            let footer = ClaudeFooterWork.parse(target.screen)
            return tasks.map { (target.sessionID, SessionBackgroundWork(claude: $0, footer: footer, capturedAt: now)) }
        }
        return Dictionary(pairs, uniquingKeysWith: { first, _ in first })
    }
}
