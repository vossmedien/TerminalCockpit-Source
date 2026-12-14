import CompanionSecurity
import Foundation

extension CompanionEnvironment {
    /// A foreground loop captures its original object graph across every await.
    func runForegroundRefresh() async {
        let sync = sync
        let commands = commands
        let presence = sync.presence
        // The lease goes up beside the first read: the Mac reads every second while it holds (TC#59).
        Task { await presence.handle(.foreground) }
        Task { await commands.recordShownReceiptNotices() }
        await sync.start()
        guard !Task.isCancelled else { return }
        await lane.follow(sync.heartbeat?.dashboardURL, transport: laneTransport, inFront: true)
        if CompanionRouter.requestedScreen == "session", !didApplyRequestedSessionRoute {
            let initial = sync.sortedSessions.first(where: \.isBusy)?.sessionID
                ?? sync.sortedSessions.first?.sessionID
            if initial != nil || router.openedSessionID != nil {
                // Foreground refresh may restart after a connection change; never replace a user's selection.
                didApplyRequestedSessionRoute = true
                if router.openedSessionID == nil {
                    router.openedSessionID = initial
                }
            }
        }
        var lastRefresh = Date()
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            Task { await presence.handle(.renew) }
            await lane.follow(sync.heartbeat?.dashboardURL, transport: laneTransport, inFront: true)
            guard commands.isAwaitingMac || Date().timeIntervalSince(lastRefresh) >= 10 else { continue }
            await sync.refresh()
            commands.prune()
            lastRefresh = Date()
        }
    }

    /// View construction is inert; the sheet's poll answers the Mac's newest offer (TCPPAIR2).
    func makePairingPresentation() throws -> CompanionPairingPresentation {
        #if DEBUG
            guard !CompanionRouter.isDemo else { throw CompanionPairingFailure.pairingRequired }
        #endif
        let flow = try CompanionSecureEnvironment.makePairingFlowV2()
        return CompanionPairingPresentation(
            flow: flow, channel: CompanionSecureEnvironment.pairingChannel(),
        ) { [weak self] expected in
            guard let self else { throw CompanionPairingFailure.pairingRequired }
            let connection = try await Task.detached {
                try CompanionSecureEnvironment.confirmedConnection(expected)
            }.value
            try Task.checkCancellation()
            try installConfirmedConnection(connection, pairID: expected.pairID)
        }
    }
}
