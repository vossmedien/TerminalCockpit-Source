import CockpitInboxFeature
import DesignSystem
import SwiftUI

/// Content cut to a height with a "whole text" toggle that only appears when something is
/// actually cut off, measured instead of guessed from the character count.
struct CollapsibleBlock<Content: View>: View {
    let collapsedHeight: CGFloat
    @ViewBuilder let content: Content
    @State private var fullHeight: CGFloat = 0
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            content
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
                .frame(maxHeight: isCollapsible && !isExpanded ? collapsedHeight : nil, alignment: .top)
                .clipped()
            if isCollapsible {
                Button(isExpanded
                    ? String(localized: "Weniger", bundle: .main)
                    : String(localized: "Ganze Antwort", bundle: .main)) {
                        withAnimation(.easeInOut(duration: 0.2)) { isExpanded.toggle() }
                    }
                    .buttonStyle(CockpitInlineButtonStyle()).font(.caption)
                    .foregroundStyle(CockpitSignal.info)
            }
        }
    }

    /// A little slack, so a toggle never reveals just one more line.
    private var isCollapsible: Bool {
        fullHeight > collapsedHeight + 24
    }
}
