import CockpitInboxFeature
import CoreDomain
import DesignSystem
import OrchestrationFeature
import ReleaseChannelFeature
import SwiftUI

extension OrchestrationDashboard {
    /// Three columns side by side when the page is wide enough, stacked otherwise; a filter shows one
    /// column. The available width decides, not the cards' one-line text width.
    func board(_ state: OrchestrationDashboardState) -> some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            Group {
                if boardWidth >= Self.sideBySideWidth {
                    HStack(alignment: .top, spacing: CockpitSpacing.medium) { columns(state) }
                } else {
                    VStack(alignment: .leading, spacing: CockpitSpacing.medium) { columns(state) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { boardWidth = $0 }
            if filter == .all, !state.resting.isEmpty {
                OrchestrationBoardColumn(
                    title: String(localized: "Betreut · derzeit ohne laufende Arbeit", bundle: .main),
                    symbol: "pause.circle", tint: .secondary, count: state.resting.count,
                ) {
                    entries(state.resting)
                }
            }
        }
    }

    static let sideBySideWidth: CGFloat = 840

    @ViewBuilder
    private func columns(_ state: OrchestrationDashboardState) -> some View {
        if filter.shows(.attention) {
            OrchestrationBoardColumn(
                title: String(localized: "Braucht dich", bundle: .main), symbol: "exclamationmark.circle.fill",
                tint: .orange, count: filteredRequests.count + state.proposals.count,
            ) {
                OrchestrationAttentionSection(
                    controller: controller, projectName: projectName(for:), requests: filteredRequests,
                    proposals: state.proposals,
                    answerRequest: requests.answer, openRequest: requests.open, chooseRequest: requests.choose,
                    project: project, showsEmptyState: true, showsHeader: false,
                )
            }
        }
        if filter.shows(.running) {
            column(running: true, sessions: state.running)
        }
        if filter.shows(.finished) {
            column(running: false, sessions: state.finished)
        }
    }

    private func column(running: Bool, sessions: [OrchestrationDashboardState.Entry]) -> some View {
        OrchestrationBoardColumn(
            title: running
                ? String(localized: "Läuft", bundle: .main) : String(localized: "Fertig", bundle: .main),
            symbol: running ? "circle.dashed" : "checkmark.circle.fill",
            tint: running ? .blue : .green, count: sessions.count,
        ) {
            if sessions.isEmpty {
                OrchestrationBoardEmpty(
                    text: running
                        ? String(localized: "Gerade arbeitet keine Session.", bundle: .main)
                        : String(localized: "Noch kein Projekt ist fertig.", bundle: .main),
                    symbol: running ? "moon.zzz" : "flag.checkered",
                )
            }
            entries(sessions)
        }
    }

    private func entries(_ sessions: [OrchestrationDashboardState.Entry]) -> some View {
        ForEach(sessions) { entry in
            if let task = entry.task {
                OrchestrationBoardCard(card: row(for: task, status: entry.status))
            } else {
                OrchestrationLiveSessionCard(session: entry.session, status: entry.status) {
                    openSession(entry.session.id)
                }
            }
        }
    }
}
