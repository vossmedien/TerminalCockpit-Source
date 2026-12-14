import DesignSystem
import Foundation
import ReleaseChannelFeature
import SwiftUI

enum WorkspaceEmptyStateAction: Equatable {
    case addProject
    case manageAccounts
    case newSession
    case browseSessions
    case showAllSessions

    var title: String {
        switch self {
        case .addProject: String(localized: "Projekt hinzufügen …", bundle: .main)
        case .manageAccounts: String(localized: "Accounts & Anmeldung …", bundle: .main)
        case .newSession: String(localized: "Neue Session konfigurieren …", bundle: .main)
        case .browseSessions: String(localized: "Bestehende Session öffnen …", bundle: .main)
        case .showAllSessions: String(localized: "Alle Sessions zeigen", bundle: .main)
        }
    }

    var systemImage: String {
        switch self {
        case .addProject: "folder.badge.plus"
        case .manageAccounts: "person.badge.key"
        case .newSession: "plus.rectangle.on.rectangle"
        case .browseSessions: "clock.arrow.trianglehead.counterclockwise.rotate.90"
        case .showAllSessions: "line.3.horizontal.decrease.circle"
        }
    }
}

struct WorkspaceEmptyState: Equatable {
    let title: String
    let symbol: String
    let message: String
    let primaryAction: WorkspaceEmptyStateAction?
    let secondaryAction: WorkspaceEmptyStateAction?
    let tertiaryAction: WorkspaceEmptyStateAction?

    init(
        title: String,
        symbol: String,
        message: String,
        primaryAction: WorkspaceEmptyStateAction?,
        secondaryAction: WorkspaceEmptyStateAction?,
        tertiaryAction: WorkspaceEmptyStateAction? = nil,
    ) {
        self.title = title
        self.symbol = symbol
        self.message = message
        self.primaryAction = primaryAction
        self.secondaryAction = secondaryAction
        self.tertiaryAction = tertiaryAction
    }

    var offersProjectImport: Bool {
        primaryAction == .addProject || secondaryAction == .addProject
    }
}

extension WorkspaceEmptyState {
    /// Sessions exist here but the remembered activity filter hides all of them.
    static func hiddenByActivityFilter(_ filter: SessionActivitySelection, count: Int) -> Self {
        Self(
            title: String(localized: "Keine passenden Sessions", bundle: .main),
            symbol: "line.3.horizontal.decrease.circle",
            message: String(
                localized: """
                0 passende Sessions. Der Filter „\(filter.title)“ blendet \(count) Sessions aus. \
                Im Statusfilter kannst du Standard (Arbeit, Rückmeldung oder blockiert) oder alle Status auswählen.
                """,
                bundle: .main,
            ),
            primaryAction: .showAllSessions,
            secondaryAction: nil,
        )
    }
}

/// Signal card for an empty workspace: rounded title, short explanation, coral main action, capsule
/// secondaries. Same texts, actions and accessibility contract as the former `ContentUnavailableView`;
/// `WorkspaceOverview.emptyStateView` adopts it by swapping the view and keeping its modifiers.
struct WorkspaceEmptyStateCard: View {
    let state: WorkspaceEmptyState
    let perform: (WorkspaceEmptyStateAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            Label(state.title, systemImage: state.symbol)
                .font(.cockpitSignal(.title2))
                .foregroundStyle(CockpitSignal.paper)
                .accessibilityAddTraits(.isHeader)
            Text(state.message)
                .font(.callout)
                .foregroundStyle(CockpitSignal.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: CockpitSpacing.small) { buttons }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: CockpitSpacing.small) { buttons }
            }
        }
        .frame(maxWidth: 520, alignment: .leading)
        .cockpitSignalCard()
        .frame(maxWidth: .infinity, minHeight: 280)
        .background(CockpitSignal.ink)
    }

    @ViewBuilder
    private var buttons: some View {
        if let action = state.primaryAction {
            Button(action.title, systemImage: action.systemImage) { perform(action) }
                .buttonStyle(CockpitSignalActionButtonStyle())
        }
        if let action = state.secondaryAction {
            capsule(action)
        }
        if let action = state.tertiaryAction {
            capsule(action)
        }
    }

    private func capsule(_ action: WorkspaceEmptyStateAction) -> some View {
        Button(action.title, systemImage: action.systemImage) { perform(action) }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
    }
}
