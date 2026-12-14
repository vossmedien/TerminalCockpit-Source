import SwiftUI

/// Measures one stable set of controls without nested adaptive candidate subtrees in the
/// installed startup's failing segmented-picker sizing path.
struct OverviewHeaderLayout: Layout {
    let spacing: CGFloat
    var minimumLeadingWidth: CGFloat?

    private func horizontal(_ subviews: Subviews, width: CGFloat?) -> Bool {
        guard let width, width.isFinite else { return true }
        let ideal = subviews.enumerated().reduce(CGFloat.zero) { total, element in
            let leading = element.offset == 0 ? minimumLeadingWidth : nil
            return total + (leading ?? element.element.sizeThatFits(.unspecified).width)
        }
        return ideal + spacing * CGFloat(max(0, subviews.count - 1)) <= width
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil }
        let horizontal = horizontal(subviews, width: width)
        let sizes = subviews.enumerated().map { index, subview in
            subview.sizeThatFits(childProposal(index: index, width: width, horizontal: horizontal, subviews: subviews))
        }
        let gaps = spacing * CGFloat(max(0, sizes.count - 1))
        return CGSize(
            width: width ?? (horizontal ? sizes.reduce(0) { $0 + $1.width } + gaps
                : sizes.map(\.width).max() ?? 0),
            height: horizontal ? sizes.map(\.height).max() ?? 0 : sizes.reduce(0) { $0 + $1.height } + gaps,
        )
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let horizontal = horizontal(subviews, width: bounds.width)
        var origin = bounds.origin
        for (index, subview) in subviews.enumerated() {
            let proposal = childProposal(index: index, width: bounds.width, horizontal: horizontal, subviews: subviews)
            let size = subview.sizeThatFits(proposal)
            subview.place(
                at: horizontal ? CGPoint(x: origin.x, y: bounds.midY) : origin,
                anchor: horizontal ? .leading : .topLeading,
                proposal: proposal,
            )
            if horizontal {
                origin.x += (proposal.width ?? size.width) + spacing
            } else {
                origin.y += size.height + spacing
            }
        }
    }

    private func childProposal(index: Int, width: CGFloat?, horizontal: Bool, subviews: Subviews) -> ProposedViewSize {
        guard horizontal else { return ProposedViewSize(width: width, height: nil) }
        guard index == 0, minimumLeadingWidth != nil, subviews.count == 2, let width else { return .unspecified }
        return ProposedViewSize(
            width: max(0, width - spacing - subviews[1].sizeThatFits(.unspecified).width),
            height: nil,
        )
    }
}
