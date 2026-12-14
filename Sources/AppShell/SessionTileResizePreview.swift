import DesignSystem
import SwiftUI

/// Outlines where tiles land when the pointer is released: the resized tile, and faintly every
/// neighbor that moves or changes size with it, in the "Hinweis" role (coral stays for "your turn").
/// Terminals stay untouched until then.
struct SessionTileResizePreview: View {
    let plan: SessionTileResizePlan

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(plan.movedIndices, id: \.self) { index in
                outline
                    .strokeBorder(CockpitSignal.info.opacity(0.45), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                    .frame(width: plan.frames[index].width, height: plan.frames[index].height)
                    .offset(x: plan.frames[index].minX, y: plan.frames[index].minY)
            }
            outline
                .fill(CockpitSignal.info.opacity(0.08))
                .strokeBorder(CockpitSignal.info.opacity(0.85), lineWidth: 2)
                .frame(width: plan.frame.width, height: plan.frame.height)
                .offset(x: plan.frame.minX, y: plan.frame.minY)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var outline: RoundedRectangle {
        RoundedRectangle(cornerRadius: CockpitRadius.tile, style: .continuous)
    }
}
