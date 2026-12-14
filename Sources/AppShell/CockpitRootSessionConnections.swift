import CoreDomain

extension CockpitRootView {
    var sessionConnectionNavigation: SessionConnectionNavigation {
        .init(
            projection: .init(
                sessions: workspaceSessions,
                links: CockpitWorkerLinks.shared.links,
            ),
            supervised: Set(orchestration?.state.settings.selectedSessions.map(\.sessionID) ?? []),
            open: openConnectedSession,
            openOrchestrator: { orchestrationDashboardBinding.wrappedValue = true },
        )
    }
}
