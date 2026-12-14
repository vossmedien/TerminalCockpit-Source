import CoreDomain
import Foundation

extension CockpitRootView {
    var resourceControlRows: [CockpitResourceControlRow] {
        let resources = CockpitResourceComposition.shared
        let facts = sessionPresentationFacts(), goals = completionGoals()
        var rows = workspaceSessions.map { session in
            let state = resources.state(for: session.id)
            let pending = resources.starts.values.filter { $0.sessionID == session.id && $0.isPending }
                .sorted { $0.request.createdAt < $1.request.createdAt }.first
            let local = sleepProtection(session)
            let running = runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
            let title: String = if scopeStopped(session) || CockpitGlobalStopPolicy.shared.isStopped {
                SessionStatus.scopeStopped(CockpitScopeStopLatch.shared.stopOrigin(
                    session: session.id, project: session.projectID,
                )).title
            } else if goals[session.id]?.state == .active {
                String(localized: "Geschützt · Aktives Ziel", bundle: .main)
            } else if running {
                (facts.statuses[session.id] ?? .checking).title
            } else {
                String(localized: "Keine Runtime verbunden", bundle: .main)
            }
            var row = CockpitResourceControlRow(
                id: session.id.rawValue.uuidString, title: session.session + " · " + session.account,
                state: state, restingTitle: title,
            )
            if resources.sleeps[session.id]?.isResumable == true, !running,
               !resources.unreadableSleepIDs.contains(session.id),
               !scopeStopped(session), !CockpitGlobalStopPolicy.shared.isStopped {
                row.resume = { requestResourceResume(session) }
            } else if state == nil, running, local.isComplete, local.blockers.isEmpty,
                      facts.statuses[session.id]?.mayBeBusy == false,
                      goals[session.id] == nil || goals[session.id]?.state == .complete {
                row.sleep = {
                    Task {
                        if await !sleepSessionForResources(session, reason: .manual) {
                            showSessionErrorMessage(String(
                                localized: "Schlaf nicht bestätigt. Arbeit und Entwürfe bleiben geschützt.",
                                bundle: .main,
                            ))
                        }
                    }
                }
            }
            if let pending {
                row.cancel = { Task { await resources.cancelStart(pending.key) } }
                row.reconcile = { Task { await resources.reconcileStart(pending.key) } }
            }
            return row
        }
        // Account-owned native starts have no invented session identity or materialized tile.
        let known = Set(allWorkspaceSessions.map(\.id))
        rows += resources.starts.values.filter { $0.isPending && $0.sessionID.map(known.contains) != true }.sorted {
            $0.request.createdAt < $1.request.createdAt
        }.map { start in
            let account = accountController.accounts.first { $0.id == start.accountID }?.alias
                ?? String(localized: "Account", bundle: .main)
            return .init(
                id: start.key, title: String(localized: "Native Laufzeit", bundle: .main) + " · " + account,
                state: resources.state(for: start), restingTitle: nil,
                cancel: { Task { await resources.cancelStart(start.key) } },
                reconcile: { Task { await resources.reconcileStart(start.key) } },
            )
        }
        rows += resources.unreadableStartKeys.sorted().map { key in
            .init(
                id: "unreadable-start/" + key, title: String(localized: "Native Laufzeit", bundle: .main),
                state: .init(
                    kind: .unknown, title: String(localized: "Startausgang ungeklärt", bundle: .main),
                    detail: String(
                        localized: "Originalzustand prüfen. Keine automatische Wiederaufnahme.",
                        bundle: .main,
                    ),
                    since: nil,
                ), restingTitle: nil,
            )
        }
        return rows
    }
}
