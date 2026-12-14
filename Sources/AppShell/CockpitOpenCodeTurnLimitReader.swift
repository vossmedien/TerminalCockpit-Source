import CoreDomain
import Foundation
import OpenCodeAdapter
import SessionFeature

extension CockpitRootView {
    /// One pass over the running OpenCode tiles. A limit ends its turn, so only tiles whose turn
    /// ended are read; every read runs off the main thread and at most once per interval.
    func readOpenCodeTurnLimits(now: Date = Date()) async {
        let openCode = workspaceSessions.filter(\.isOpenCodeSession)
        guard !openCode.isEmpty else { return }
        // Archived OpenCode tiles keep their handled 429: a reopen must not take it as new.
        CockpitOpenCodeTurnLimit.retain(Set(allWorkspaceSessions.lazy.filter(\.isOpenCodeSession).map(\.id)))
        let statuses = sessionPresentationFacts().statuses
        for session in openCode {
            guard session.threadID != nil, CockpitOpenCodeTurnLimit.mayRead(session.id, now: now),
                  runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
                  (statuses[session.id] ?? .checking).isBusy == false else { continue }
            await readOpenCodeTurnLimit(session, now: now)
        }
    }

    func readOpenCodeTurnLimit(_ session: WorkspaceSession, now: Date) async {
        guard let threadID = session.threadID else { return }
        CockpitOpenCodeTurnLimit.markRead(session.id, now: now)
        let data: Data?
        if let override = openCodeTurnExportOverride {
            // Lab seam: the recorded provider error shape instead of a live limit, which no test can
            // provoke (a real 429 needs the provider's own window).
            data = await override(threadID)
        } else {
            guard let lookup = try? await openCodeTileLookup(session) else { return }
            data = await openCodeJournalExport(threadID: threadID, lookup: lookup)
        }
        guard let data else { return }
        let found = await Task.detached(priority: .utility) {
            OpenCodeSessionLookup.lastTurnLimitMarker(in: data)
        }.value
        guard let marker = found else {
            CockpitOpenCodeTurnLimit.clear(session.id)
            return
        }
        guard let current = workspaceSessions.session(session.id),
              RuntimeSwitchSourceBinding(current) == RuntimeSwitchSourceBinding(session),
              CockpitOpenCodeTurnLimit.note(current, marker: marker, now: now)
        else { return }
        replaceWorkspaceSession(current.appendingTranscriptLine(.init(
            text: "Anbieterlimit im laufenden Turn: dieses Konto gilt als erschöpft. Der Wechsel nimmt das "
                + "nächste startbare Konto desselben Anbieters; nach dem Reset startet wieder das Gratismodell.",
            tone: .warning,
        )))
        await persistSessionsAndTiles()
    }
}
