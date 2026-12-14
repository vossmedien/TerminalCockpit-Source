import AccountRuntimeAdapter
import CoreDomain
import Foundation
import PersistenceAPI
import SessionFeature

/// A held runtime switch keeps its tile out of every restore (`permitsRestore`) and every binding change
/// (`requireReleased`). Before 12.11.2026 nothing but an app start ever released it, and that start returned
/// early for a deleted session or failed forever for a tile rebound since (TC#71): a reopen ended in a silent
/// `RESTORE_INCOMPLETE` after it had already released the tile's STOP latch.
extension CockpitRuntimeSwitchTransactions {
    static func requireReleased(_ id: SessionID) throws {
        guard executing != id, held.contains(id) else { return }
        throw NativeControlError(
            "SWITCH_HELD: Ein Laufzeitwechsel dieser Kachel ist nicht abgeschlossen; "
                + "ein ausdrückliches Wiederöffnen oder ein neuer Wechsel nimmt ihn zuerst zurück.",
        )
    }

    static func heldDetail(_ transaction: RuntimeSwitchTransaction?) -> String {
        guard let transaction else { return "SWITCH_HELD: Wechseljournal nicht lesbar; die Kachel bleibt gestoppt." }
        let from = transaction.intent.sourceTarget, to = transaction.intent.target
        return "SWITCH_HELD: Laufzeitwechsel \(transaction.intent.requestID.uuidString.prefix(8)) "
            + "\(from.model) → \(to.model) steht in Phase \(transaction.phase.rawValue): "
            + (transaction.failure ?? "ohne Grund")
    }
}

extension CockpitRootView {
    /// An explicit request (reopen, switch, stopped binding change) releases its tile's held switch once:
    /// a superseded journal closes, any other rolls back through the restart path. Still held → `SWITCH_HELD`.
    /// Returns whether a held switch was released here.
    @discardableResult
    func releaseHeldRuntimeSwitch(of id: SessionID) async throws -> Bool {
        guard CockpitRuntimeSwitchTransactions.held.contains(id) else { return false }
        guard !CockpitRuntimeSwitchTransactions.live.contains(id),
              runtimeStore.runtime(for: id)?.lifecycle.isRunning != true else {
            throw NativeControlError("SWITCH_HELD: Der Laufzeitwechsel dieser Kachel läuft noch.")
        }
        let store = RuntimeSwitchTransactionStore.shared
        guard let latest = try? await store.latest(sessionID: id) else {
            throw NativeControlError(CockpitRuntimeSwitchTransactions.heldDetail(nil))
        }
        if latest.phase.isTerminal {
            CockpitRuntimeSwitchTransactions.held.remove(id)
            return true
        }
        await settleHeldRuntimeSwitch(latest)
        guard !CockpitRuntimeSwitchTransactions.held.contains(id) else {
            let after = try? await store.latest(sessionID: id)
            throw NativeControlError(CockpitRuntimeSwitchTransactions.heldDetail(after ?? latest))
        }
        return true
    }

    /// Before a user-requested binding change: its tile's held switch is released first; a rollback that put
    /// the tile back on another binding ends the request, which named the old one. Without a release, a stale
    /// request stays the caller's own case (its binding guards answer it). Then the tile must be awake.
    func requireRuntimeSwitchSourceReady(_ source: WorkspaceSession) async throws {
        guard try await releaseHeldRuntimeSwitch(of: source.id) else {
            try Self.requireAwakeForRuntimeSwitch(source.id)
            return
        }
        guard workspaceSessions.contains(where: {
            $0.id == source.id && RuntimeSwitchSourceBinding($0) == RuntimeSwitchSourceBinding(source)
        }) else {
            throw NativeControlError(
                "SWITCH_ROLLED_BACK: Ein hängender Wechsel wurde zurückgenommen; die Kachel liegt wieder auf "
                    + "ihrer Quelle. Bitte die Auswahl erneut treffen.",
            )
        }
        try Self.requireAwakeForRuntimeSwitch(source.id)
    }

    /// Ends one open journal: closed without a native step when its tile is gone or stopped on a third
    /// binding (no writer of the switch can run there), otherwise rolled back as after a restart.
    func settleHeldRuntimeSwitch(_ transaction: RuntimeSwitchTransaction) async {
        let id = transaction.intent.source.id
        let coordinator = CockpitRuntimeSwitchTransactions.coordinator
        if let reason = supersededRuntimeSwitchReason(transaction) {
            do {
                _ = try await coordinator.closeSuperseded(transaction.intent, reason: reason)
                CockpitRuntimeSwitchTransactions.held.remove(id)
                let request = transaction.intent.requestID
                CockpitOrchestrationLog.logger.notice(
                    "runtime switch \(request, privacy: .public) closed: \(reason, privacy: .public)",
                )
            } catch {
                projectNotice = ProjectNotice(title: "Laufzeitwechsel angehalten", message: error.localizedDescription)
            }
            return
        }
        guard let current = workspaceSessions.first(where: { $0.id == id }) else { return }
        let source = runtimeSwitchSession(transaction.intent.source, template: current)
        let adapter = CockpitRuntimeSwitchAdapter(root: self, source: source) {
            throw NativeControlError("Nach App-Neustart bleibt die Quelle bis zum regulären Resume gestoppt.")
        }
        do {
            // The rollback's own binding checks pass `requireReleased` as the switch's executor.
            _ = try await CockpitRuntimeSwitchTransactions.$executing.withValue(id) {
                try await coordinator.rollBackInterrupted(transaction.intent, adapter: adapter)
            }
            CockpitRuntimeSwitchTransactions.held.remove(id)
        } catch {
            projectNotice = ProjectNotice(title: "Laufzeitwechsel angehalten", message: error.localizedDescription)
        }
    }

    /// Why a journal no longer belongs to its tile, or nil when its rollback is still the way back. A
    /// missing session counts only once the workspace loaded; an unloaded one proves nothing.
    func supersededRuntimeSwitchReason(_ transaction: RuntimeSwitchTransaction) -> String? {
        let id = transaction.intent.source.id
        guard let current = revivedSession(where: { $0.id == id }) else {
            let loaded = persistenceController.restoreFailure == nil && !allWorkspaceSessions.isEmpty
            return loaded ? "Die Session gibt es nicht mehr." : nil
        }
        guard runtimeStore.runtime(for: id)?.lifecycle.isRunning != true,
              runtimeStore.runtime(for: id)?.lifecycle.processIdentifier == nil,
              !Self.runtimeSwitchBinds(
                  transaction, current: current, session: { runtimeSwitchSession($0, template: current) },
              ) else { return nil }
        return "Die gestoppte Kachel trägt inzwischen eine andere Bindung."
    }

    /// The tile is on the switch's source or target binding (`session` builds a reference's tile).
    static func runtimeSwitchBinds(
        _ transaction: RuntimeSwitchTransaction, current: WorkspaceSession,
        session: (PersistedSessionReference) -> WorkspaceSession,
    ) -> Bool {
        current.projectID == transaction.intent.source.projectID
            && [transaction.intent.source, transaction.target].compactMap(\.self).contains {
                RuntimeSwitchSourceBinding(session($0)) == RuntimeSwitchSourceBinding(current)
            }
    }
}
