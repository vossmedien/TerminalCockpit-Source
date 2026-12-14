import CoreDomain
import DesignSystem
import SwiftUI

struct ProjectConnectionStrip: View {
    let sessions: [WorkspaceSession]
    @Environment(\.sessionConnections) private var navigation

    var body: some View {
        let connected = sessions.filter { !navigation.projection.connections(for: $0.id).isEmpty }
        if !connected.isEmpty {
            let title = String(localized: "Verknüpfte Sessions: \(connected.count)", bundle: .main)
            CockpitSignalBand(role: .neutral, title: title) {
                Menu {
                    ForEach(connected) { session in
                        Section(session.project + " · " + session.session) {
                            ForEach(navigation.projection.connections(for: session.id)) { peer in
                                Button(action: { navigation.open(peer.peerID) }, label: {
                                    Label(peer.menuTitle, systemImage: peer.symbol)
                                })
                            }
                        }
                    }
                } label: {
                    Label {
                        Text(String(localized: "Öffnen", bundle: .main))
                    } icon: {
                        Image(systemName: "point.3.connected.trianglepath.dotted").accessibilityHidden(true)
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel(String(localized: "Verknüpfte Session öffnen", bundle: .main))
                .accessibilityHint(title)
                .accessibilityIdentifier("project.session-connections")
            }
        }
    }
}
