import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import ReleaseChannelFeature
import SwiftUI

struct SessionTileDragHandle: View {
    let sessionID: UUID
    @Environment(\.sessionTileMoveHandler) private var moveHandler

    var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(.caption.weight(.semibold))
            .foregroundStyle(CockpitSignal.secondary)
            .frame(
                width: CockpitLayout.minimumInteractiveSize,
                height: CockpitLayout.minimumInteractiveSize,
            )
            .contentShape(.rect)
            .pointerStyle(.grabIdle)
            .help(String(
                localized: "Ziehen zum Verschieben; ⇧ oder ⌘ teilt die Zielkachel 50/50 (⌥⌘← / ⌥⌘→)",
                bundle: .main,
            ))
            .accessibilityLabel(String(localized: "Kachel verschieben", bundle: .main))
            .accessibilityHint(String(
                localized: """
                Kopfzeile auf freie Fläche ziehen; mit Umschalt oder Befehl die Zielkachel teilen; \
                im Session-Menü unter „Position“ verschieben
                """,
                bundle: .main,
            ))
            .accessibilityActions {
                ForEach(SessionTileMoveStep.allCases, id: \.self) { step in
                    Button(step.title) { moveHandler?.step(SessionID(rawValue: sessionID), step) }
                }
            }
    }
}

/// How the grid lets a tile's header and menu move that tile.
struct SessionTileMoveHandler {
    static let coordinateSpace = "cockpit.sessionGrid"

    let changed: @MainActor (SessionID, DragGesture.Value) -> Void
    let ended: @MainActor (SessionID, DragGesture.Value) -> Void
    /// The gesture stopped without an end (the system cancelled it) at the given time: the tile goes
    /// back unchanged, unless a new drag began after that.
    let cancelled: @MainActor (SessionID, ContinuousClock.Instant) -> Void
    let step: @MainActor (SessionID, SessionTileMoveStep) -> Void
    let canStep: @MainActor (SessionID, SessionTileMoveStep) -> Bool
}

extension EnvironmentValues {
    @Entry var sessionTileMoveHandler: SessionTileMoveHandler?
}

/// Four compact buttons in the tile menu that move the tile through the grid.
struct SessionTilePositionRow: View {
    let sessionID: SessionID
    let handler: SessionTileMoveHandler
    let done: () -> Void

    var body: some View {
        HStack(spacing: CockpitSpacing.xSmall) {
            ForEach(SessionTileMoveStep.allCases, id: \.self) { step in
                Button(step.title, systemImage: step.symbol) {
                    done()
                    handler.step(sessionID, step)
                }
                .labelStyle(.iconOnly)
                .help(step.title)
                .disabled(!handler.canStep(sessionID, step))
            }
        }
        .buttonStyle(CockpitIconButtonStyle())
        .padding(.horizontal, CockpitSpacing.small)
    }
}
