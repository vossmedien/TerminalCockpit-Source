import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

/// Small status marks for the compact sidebar: running sessions per project and the coordinator.
struct SidebarActivityIndicator: View {
    enum State: Equatable {
        case none
        case running(Int)
        case waiting
        case idle
        case active
        case evaluating
    }

    let state: State

    var body: some View {
        switch state {
        case .none:
            EmptyView()
        case let .running(count) where count > 1:
            Text(verbatim: "\(count)")
                .font(.system(size: 8, weight: .bold)).monospacedDigit().foregroundStyle(CockpitSignal.onColor)
                .frame(width: 13, height: 13)
                .background(CockpitSignal.working, in: Circle())
                .offset(x: 6, y: -5)
                .accessibilityLabel(String(localized: "\(count) laufende Sessions", bundle: .main))
        case let .running(count):
            dot(CockpitSignal.workingText)
                .accessibilityLabel(String(localized: "\(count) laufende Sessions", bundle: .main))
        case .waiting:
            dot(CockpitSignal.actionText).accessibilityLabel(String(localized: "Wartet auf dich", bundle: .main))
        case .idle:
            dot(Color.secondary.opacity(0.6)).accessibilityLabel(String(localized: "Bereit", bundle: .main))
        case .active:
            dot(CockpitSignal.workingText).accessibilityLabel(String(localized: "Orchestrierung aktiv", bundle: .main))
        case .evaluating:
            dot(CockpitSignal.info).accessibilityLabel(String(localized: "Orchestrator bewertet gerade", bundle: .main))
        }
    }

    private func dot(_ color: Color) -> some View {
        Circle().fill(color).frame(width: 8, height: 8).offset(x: 5, y: -4)
    }
}

extension CockpitRootView {
    var orchestrationActivity: SidebarActivityIndicator.State {
        guard let orchestration, orchestration.state.settings.enabled else { return .none }
        if orchestration.isEvaluating {
            return .evaluating
        }
        return orchestration.isPaused ? .none : .active
    }

    /// Opening the orchestration tab also leaves a focused session or detail view.
    var orchestrationDashboardBinding: Binding<Bool> {
        Binding(get: { showsOrchestrationDashboard }, set: { shows in
            if shows, focusedSessionID != nil {
                dismissFocusedSession()
            }
            showsOrchestrationDashboard = shows
            if shows {
                showsSessionHistory = false
                showsJevActivity = false
            }
        })
    }
}
