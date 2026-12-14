import CoreDomain
import DesignSystem
import SwiftUI

/// "Jev & Agenten": Jev's state and verdicts on one tab, the subagents on their own. Opening either tab
/// only reads the kept history and the keychain status; it never asks the model.
struct JevActivityView: View {
    enum Tab: String, CaseIterable {
        case jev, agents

        var title: String {
            switch self {
            case .jev: "Jev"
            case .agents: "Agenten"
            }
        }
    }

    let sessions: [WorkspaceSession]
    let subagents: [SessionID: SessionSubagentSummary]
    let openSession: (SessionID) -> Void
    let openSettings: () -> Void
    private let jev = CockpitJev.shared
    @AppStorage("cockpit.jev.activityTab") private var tab = Tab.jev

    var body: some View {
        VStack(spacing: 0) {
            Picker("Bereich", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize().padding(.top, 12)
            .accessibilityIdentifier("jev.tab")
            switch tab {
            case .jev:
                JevOverview(jev: jev, openSettings: openSettings, openSession: openSession)
            case .agents:
                ScrollView {
                    JevAgentActivity(sessions: sessions, summaries: subagents, openSession: openSession)
                        .padding(24).frame(maxWidth: 1200, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }
        }
        .background(CockpitSignal.ink)
        .task { await jev.loadHistory(); await jev.refreshKeyStatus() }
    }
}
