import CoreDomain
import DesignSystem
import Foundation
import SwiftUI

struct SessionTileResizeHandle: View {
    let sessionID: SessionID
    let size: CGSize
    /// Bottom trailing, or only bottom where the grid fixes the tile's trailing edge.
    let direction: SessionTileResizeDirection

    @Environment(\.sessionTileResizeHandler) private var handler

    var body: some View {
        resizeGlyph
            .frame(
                width: CockpitLayout.minimumInteractiveSize,
                height: CockpitLayout.minimumInteractiveSize,
            )
            .overlay {
                SessionTileResizeRegion(sessionID: sessionID, direction: direction)
                    .accessibilityHidden(true)
            }
            .help(String(localized: "Ziehen, um die Kachelgröße zu ändern", bundle: .main))
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(.leftArrow) { adjust(.narrower) }
            .onKeyPress(.rightArrow) { adjust(.wider) }
            .onKeyPress(.upArrow) { adjust(.shorter) }
            .onKeyPress(.downArrow) { adjust(.taller) }
            .accessibilityElement()
            .accessibilityLabel(String(localized: "Kachelgröße ändern", bundle: .main))
            .accessibilityValue(accessibilityValue)
            .accessibilityHint(String(
                localized: "Mit den Pfeiltasten oder VoiceOver-Aktionen die Größe ändern",
                bundle: .main,
            ))
            .accessibilityAction(named: String(localized: "Breiter", bundle: .main)) { adjust(.wider) }
            .accessibilityAction(named: String(localized: "Schmaler", bundle: .main)) { adjust(.narrower) }
            .accessibilityAction(named: String(localized: "Höher", bundle: .main)) { adjust(.taller) }
            .accessibilityAction(named: String(localized: "Niedriger", bundle: .main)) { adjust(.shorter) }
            .accessibilityAction(named: String(localized: "Standardgröße", bundle: .main)) { adjust(.standard) }
    }

    private var resizeGlyph: some View {
        Path { path in
            path.move(to: CGPoint(x: 8, y: 22))
            path.addLine(to: CGPoint(x: 22, y: 8))
            path.move(to: CGPoint(x: 14, y: 22))
            path.addLine(to: CGPoint(x: 22, y: 14))
        }
        .stroke(.secondary.opacity(0.75), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
    }

    private var accessibilityValue: String {
        String(
            localized: "\(Int(size.width.rounded())) × \(Int(size.height.rounded())) Punkte",
            bundle: .main,
        )
    }

    @discardableResult
    private func adjust(_ step: SessionTileResizeHandler.Step) -> KeyPress.Result {
        handler?.step(sessionID, step)
        return .handled
    }
}
