import Foundation

enum CockpitSystemEvent: Equatable {
    case willSleep
    case didWake
    case displayConfigurationChanged
}

struct CockpitSystemRecoveryPlan: Equatable {
    let persistWindowState: Bool
    let refreshRuntimeState: Bool
    let reconcileWindowFrames: Bool

    static func plan(for event: CockpitSystemEvent) -> Self {
        switch event {
        case .willSleep:
            Self(
                persistWindowState: true,
                refreshRuntimeState: false,
                reconcileWindowFrames: false,
            )
        case .didWake:
            Self(
                persistWindowState: false,
                refreshRuntimeState: true,
                reconcileWindowFrames: true,
            )
        case .displayConfigurationChanged:
            Self(
                persistWindowState: true,
                refreshRuntimeState: false,
                reconcileWindowFrames: true,
            )
        }
    }
}

extension CockpitRootView {
    func handleSystemEvent(_ event: CockpitSystemEvent) {
        let plan = CockpitSystemRecoveryPlan.plan(for: event)
        if plan.persistWindowState {
            persistWindowLayout()
            Task { await persistenceController.saveLayout() }
        }
        if plan.refreshRuntimeState {
            Task {
                await projectController.load()
                await usageController.refresh()
                await refreshSessionCatalog()
            }
        }
    }
}
