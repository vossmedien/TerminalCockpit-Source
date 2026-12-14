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

    static func workerTokens(for taskClass: DelegationTaskClass?) -> Int {
        switch taskClass {
        case .mechanical: 150_000
        case .routine: 250_000
        case .demanding, nil: workerTokens
        }
    }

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
