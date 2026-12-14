import Foundation

/// Which user-defaults keys are cockpit business state, and how urgently each one must reach the disk.
/// A key listed here lives in its own file under `State/Defaults` instead of the app's preferences;
/// every other key, the presentation preferences, stays in `UserDefaults.standard`.
///
/// One region is one key, or one family of keys sharing a prefix. A change writes only its region.
/// Control receipts, stop states, delivery evidence and restart memory are `immediate`: the write is
/// on disk before `set` returns, so a hard kill loses none of them. Ledgers, caches and layouts are
/// `debounced` and reach the disk within a second of the last change, five at most.
///
/// A key belongs here only when every reader and writer goes through `UserDefaults.cockpit`;
/// a reader still on `.standard` would see the key vanish after the migration.
struct CockpitPersistenceRegions: Sendable {
    enum Urgency: Sendable {
        case immediate
        case debounced
    }

    struct Region: Hashable, Sendable {
        /// The file name in the store; a prefix family is named `prefix.<prefix>`.
        let name: String
        let urgency: Urgency
        let prefix: String?
    }

    private let exact: [String: Region]
    private let prefixed: [Region]

    init(immediate: [String], debounced: [String], debouncedPrefixes: [String] = []) {
        var exact: [String: Region] = [:]
        for key in immediate {
            exact[key] = Region(name: key, urgency: .immediate, prefix: nil)
        }
        for key in debounced {
            exact[key] = Region(name: key, urgency: .debounced, prefix: nil)
        }
        self.exact = exact
        prefixed = debouncedPrefixes.map {
            Region(
                name: "prefix.\($0.trimmingCharacters(in: CharacterSet(charactersIn: ".")))",
                urgency: .debounced,
                prefix: $0,
            )
        }
    }

    var all: [Region] {
        Array(exact.values) + prefixed
    }

    func region(for key: String) -> Region? {
        if let region = exact[key] {
            return region
        }
        return prefixed.first { key.hasPrefix($0.prefix ?? "\u{0}") }
    }

    /// The cockpit's business keys. Measured on 13.11.2026 (build 1909): 484 keys, 1.52 MB; these
    /// regions hold all but about 10 KB of it (TC#85).
    static let cockpit = CockpitPersistenceRegions(
        immediate: stopStates + receipts + restartMemory,
        debounced: ledgers + caches,
        debouncedPrefixes: [
            "cockpit.resources.sleep.",
            "cockpit.resources.last-use.",
            "cockpit.resources.start.",
            "companion.orphan-inventory.",
        ],
    )

    /// Stop, pause and failover decisions the user or the cockpit made; losing one restarts work.
    private static let stopStates = [
        "CockpitScopeStopLatch.v1", "CockpitGlobalStopLatch.v1", "cockpit.sessions.stopped-by-user",
        "cockpit.orchestration.paused-by-user", "cockpit.global-stop.last-running",
        "cockpit.global-stop.last-active-goals", "cockpit.global-stop.active-goal-bindings",
        "cockpit.native-goal.manual-pauses", "cockpit.sessions.global-failover-binding-batch.v1",
        "CockpitBoardStartSettings.v1",
        "cockpit.projects.account-bindings",
    ]

    /// Control receipts and delivery evidence: commands handled, inputs held, workers delegated.
    private static let receipts = [
        "cockpit.sessions.claude-migration-receipts", "cockpit.sessions.account-exhaustion-fallback-receipts",
        "cockpit.user-instructions.receipts", "cockpit.companion.command-entries",
        "cockpit.companion.command-entries.v2", "cockpit.companion.handled-commands",
        "cockpit.companion.receipt-removals", "cockpit.companion.voice-requests", "cockpit.voice.dispatch-ledger",
        "cockpit.voice.dispatch-ledger.first-seen", "cockpit.companion.queued-instructions",
        "cockpit.companion.forwarded-device-grants",
        "cockpit.companion.question-bindings", "cockpit.orchestrator.workers", "cockpit.sessions.worker-rest-starts",
        "cockpit.sessions.worker-reopen-protection", "cockpit.lead-account-notice.held-inputs",
        "cockpit.claude.pending-first-messages", "cockpit.claude.pending-first-messages-queued-at",
        "cockpit.project-lead.pending-messages", "cockpit.sleep-rebind.pending", "cockpit.sleep-switch-away.pending",
        "cockpit.delegations.started-sweep-v1", "cockpit.claude.api-keyhelper-bindings",
        "cockpit.claude.api-keyhelper-superseded",
    ]

    /// What a restart resumes: running sessions, active goals and their bindings.
    private static let restartMemory = [
        "cockpit.restore.running-session-ids", "cockpit.restore.active-goal-session-ids",
        "cockpit.restore.active-goal-bindings", "cockpit.restore.observed-active-goal-session-ids",
        "cockpit.restore.observed-goal-bindings", "cockpit.restore.orchestration-running",
        "cockpit.restore.active-turn-session-ids", "cockpit.restore.active-turn-version",
        "cockpit.restore.continued-goal-interruptions", "cockpit.claude.goals", "cockpit.claude.goal-waits",
        "cockpit.native-goal.resume-confirmation-attempts",
    ]

    /// Announcement and read ledgers, session bookkeeping and account history.
    private static let ledgers = [
        "cockpit.claude.announced-goals", "cockpit.checklist.announced", "cockpit.parallel-work.reported",
        "cockpit.finished-goals.noted", "cockpit.questions.notified-by-session", "cockpit.questions.announced",
        "cockpit.questions.snoozed", "cockpit.worker-report.stuck-notices",
        "cockpit.reply-flags.marks", "cockpit.reply-flags.announced", "cockpit.notifications.dismissed",
        "cockpit.lead-watchdog.announced", "cockpit.undelivered-briefs.noticed.v1",
        "cockpit.undelivered-briefs.lost.v1",
        "cockpit.lead-account-notice.announced", "cockpit.opencode.blocked-models-notified",
        "cockpit.opencode.limited-accounts", "cockpit.project-lead.read-messages.v4.boundary-messages",
        "cockpit.project-lead.read-messages.v4.read-through", "cockpit.session-results.unread",
        "cockpit.sessions.roles", "cockpit.sessions.tile-predecessors", "cockpit.tiles.closed-at",
        "cockpit.sessions.provider-origins", "cockpit.sessions.manual-titles", "cockpit.projects.worktrees",
        "cockpit.sessions.last-new-session-settings", "cockpit.limit-switch-failures",
        "cockpit.sessions.account-fallback-groups", "cockpit.opencode.handled-turn-limits",
        "cockpit.accounts.last-switch", "cockpit.account-credit-refusals", "cockpit.lead.review.baseline",
        "cockpit.codex-credit-ring.highest-known", "cockpit.workspace.recent-opened",
    ]

    /// Caches and per-view layouts that are rebuilt or merely re-arranged when lost.
    private static let caches = [
        "cockpit.grid.project-view-tile-layouts.v2", "cockpit.grid.project-view-tile-layouts",
        "cockpit.companion.question-first-seen", "companion.mirror.material.v1", "companion.alerts.reconciled-at",
        "cockpit.companion.phone-presence", "voice.conversation.history.v1",
    ]
}
