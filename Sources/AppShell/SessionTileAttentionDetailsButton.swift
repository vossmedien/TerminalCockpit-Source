import CockpitInboxFeature
import DesignSystem
import Foundation
import SwiftUI

struct SessionTileAttentionDetailsButton: View {
    let status: SessionTilePresentationStatus
    @Binding var isPresented: Bool
    let perform: (SessionTilePresentationStatus.Action) -> Void
    let systemCheck: () -> Void

    var body: some View {
        if let detail = status.detail {
            Button {
                isPresented.toggle()
            } label: {
                Label(String(localized: "Statusdetails", bundle: .main), systemImage: "info.circle")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(CockpitIconButtonStyle(isActive: isPresented))
            .help(String(localized: "Details zu \(status.title)", bundle: .main))
            .accessibilityLabel(String(localized: "Statusdetails: \(status.title)", bundle: .main))
            .cockpitPopover(isPresented: $isPresented, arrowEdge: .bottom) {
                ScrollView {
                    VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
                        Label(status.title, systemImage: status.systemImage)
                            .font(.headline)
                            .foregroundStyle(status.color)
                        Text(detail)
                            .fixedSize(horizontal: false, vertical: true)
                        if let action = status.action {
                            Button {
                                isPresented = false
                                perform(action)
                            } label: {
                                Label(action.title, systemImage: action.systemImage)
                            }
                            .buttonStyle(CockpitSignalActionButtonStyle())
                        }
                        if offersAccountSystemCheck {
                            Button {
                                isPresented = false
                                systemCheck()
                            } label: {
                                Label(
                                    String(localized: "Codex-Systemcheck …", bundle: .main),
                                    systemImage: "stethoscope",
                                )
                            }
                            .buttonStyle(CockpitSignalCapsuleButtonStyle())
                            .accessibilityHint(String(
                                localized: "Öffnet den profilgebundenen Check, ohne ihn automatisch zu starten.",
                                bundle: .main,
                            ))
                        }
                    }
                    .padding(CockpitSpacing.large)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(
                    minWidth: 280, idealWidth: 360, maxWidth: .infinity,
                    minHeight: 120, idealHeight: 220, maxHeight: .infinity,
                )
            }
        }
    }

    private var offersAccountSystemCheck: Bool {
        status.action == .authenticate || status.action == .reconnect
    }
}
