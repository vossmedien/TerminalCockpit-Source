import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature

/// When Cockpit-started leads and workers compact, in tokens of active context. One place for both
/// engines: Claude takes it as `--autocompact <n>k`, Codex as `model_auto_compact_token_limit` on
/// `thread/start`. The user's own tiles keep their model's window (nil).
enum CockpitCompactionWindows {
    /// Claude's documented minimum for `--autocompact`; no class window goes below it.
    static let minimumTokens = 100_000

    /// Opus 5.5 workers run with the 1M window by default and re-read up to ~970k tokens per turn
    /// (docs/evals/TOKEN_USAGE_BY_MODEL_2026-10.md); workers compact at 400k instead. Codex workers use
    /// the same value: it lies below Codex's 90 % clamp of Sol's 500k window (450k).
    /// This is also the window of a worker whose task class is unknown and of a demanding one.
    static let workerTokens = 400_000

    /// A worker's window is decided up front from its task class, together with model and effort, and then
    /// stays (user decision 26.10.2026). Mechanical tasks are short (median 1 turn, ~0.45M cache read per
    /// delegation, docs/evals/DELEGATION_COST_BY_CLASS.md); a smaller window cuts the per-turn re-read.
    /// Routine work gets room for a bounded implementation, demanding work keeps `workerTokens`.
    /// Ceiling: fixed values per class; derive from `Scripts/delegation-token-report.py --by class` context
    /// data. OpenCode has no threshold: its `compaction` block only takes a buffer (`reserved`, deprecated)
    /// below the model's own window, so no class window is applied there.
    static func workerTokens(for taskClass: DelegationTaskClass?) -> Int {
        switch taskClass {
        case .mechanical: 150_000
        case .routine: 250_000
        case .demanding, nil: workerTokens
        }
    }

    /// A lead coordinates, reads reports and decides; its context grows with every handback and is
    /// re-read each turn. Starting value only – aus Messung ableiten: `Scripts/delegation-token-report.py
    /// --by lead` reports context per lead turn (Claude leads 19.10.2026: P90 109k, max 149k). After
    /// compaction the Cockpit injects the lead state (`CockpitLeadCompactionState`), so open delegations
    /// survive a smaller window. Claude only; Codex leads use `codexLeadTokens`.
    /// Ceiling: one fixed value for every lead; a per-project value would come from that measurement.
    static let leadTokens = 200_000

    /// Codex leads: see `CodexCompactionLimit.lead` (derived from the lead measurement).
    static let codexLeadTokens = CodexCompactionLimit.lead

    /// Leads first: a lead tile that is also flagged as worker still coordinates.
    static func tokens(isProjectLead: Bool, isWorker: Bool, taskClass: DelegationTaskClass? = nil) -> Int? {
        isProjectLead ? leadTokens : isWorker ? workerTokens(for: taskClass) : nil
    }

    /// Codex's `model_auto_compact_token_limit` for a new lead or worker thread: the class window, never
    /// above Codex's own worker limit and never below Claude's documented minimum.
    static func codexTokens(isProjectLead: Bool, isWorker: Bool, taskClass: DelegationTaskClass? = nil) -> Int? {
        if isProjectLead {
            return codexLeadTokens
        }
        guard isWorker else { return nil }
        return max(minimumTokens, min(workerTokens(for: taskClass), CodexCompactionLimit.worker))
    }

    /// Claude's `--autocompact` value, e.g. "200k".
    static func claudeWindow(isProjectLead: Bool, isWorker: Bool, taskClass: DelegationTaskClass? = nil) -> String? {
        tokens(isProjectLead: isProjectLead, isWorker: isWorker, taskClass: taskClass).map { "\($0 / 1000)k" }
    }
}

extension CockpitRootView {
    /// The Codex limit of a lead or worker tile; nil for the user's own tiles.
    func codexCompactionLimit(_ sessionID: SessionID, isWorker: Bool = false) -> Int? {
        CockpitCompactionWindows.codexTokens(
            isProjectLead: isProjectLeadTile(sessionID), isWorker: isWorker || isWorkerTile(sessionID),
            taskClass: workerTaskClass(sessionID),
        )
    }

    /// A new Codex lead or worker thread compacts at its window; Codex applies it on `thread/start`.
    func compactingConnection(
        _ connection: OrchestrationTerminalConnection, sessionID: SessionID, isWorker: Bool,
    ) -> CodexNativeSessionConnection {
        var native = CodexNativeSessionConnection(connection, sessionID: sessionID)
        native.autoCompactTokenLimit = codexCompactionLimit(sessionID, isWorker: isWorker)
        return native
    }
}
