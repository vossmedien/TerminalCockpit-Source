import CockpitInboxFeature
import CoreDomain
import DesignSystem
import ReleaseChannelFeature
import SwiftUI

struct SessionConnectionNavigation {
    var projection = SessionConnectionProjection(sessions: [], links: [:])
    var supervised: Set<SessionID> = []
    var open: (SessionID) -> Void = { _ in }
    var openOrchestrator: () -> Void = {}
}

extension EnvironmentValues {
    @Entry var sessionConnections = SessionConnectionNavigation()
}

struct SessionConnectionStrip: View {
    let sessionID: SessionID
    @Environment(\.sessionConnections) private var navigation

    var body: some View {
        let peers = navigation.projection.connections(for: sessionID)
        if !peers.isEmpty || navigation.supervised.contains(sessionID) {
            HStack(spacing: CockpitSpacing.small) {
                if navigation.supervised.contains(sessionID) {
                    Button(
                        "Orchestrator",
                        systemImage: "point.3.connected.trianglepath.dotted",
                        action: navigation.openOrchestrator,
                    )
                }
                if !peers.isEmpty {
                    Menu {
                        ForEach(peers) { peer in
                            Button(action: { navigation.open(peer.peerID) }, label: {
                                Label(peer.menuTitle, systemImage: peer.symbol)
                            })
                        }
                    } label: {
                        Label(
                            String(localized: "\(peers.count) Verbindungen", bundle: .main),
                            systemImage: "point.3.filled.connected.trianglepath.dotted",
                        )
                    }
                    .menuStyle(.borderlessButton)
                }
                Spacer(minLength: 0)
            }
            .font(.caption)
            .buttonStyle(.borderless)
            .padding(.horizontal, CockpitSpacing.medium)
            .padding(.vertical, CockpitSpacing.xSmall)
            .accessibilityIdentifier("session.connections.\(sessionID.rawValue)")
        }
    }
}

extension SessionConnection {
    var symbol: String {
        switch relation {
        case .requester: "arrow.turn.up.left"
        case .worker: "arrow.turn.down.right"
        }
    }

    var menuTitle: String {
        let name = project + " · " + session
        return switch relation {
        case .requester: String(localized: "Auftrag von \(name)", bundle: .main)
        case .worker where reported: String(localized: "Ergebnis gemeldet · \(name)", bundle: .main)
        case .worker: String(localized: "Delegiert an \(name)", bundle: .main)
        }
    }
}
