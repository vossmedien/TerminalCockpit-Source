import SwiftUI

/// The stack in a window corner: the most important `limit` notices, the rest behind one button that
/// shows them all. At the bottom edge the button sits above the cards, away from the corner.
public struct CockpitSignalNoticeStack<Item: Identifiable, Card: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsAll = false
    @State private var contentHeight: CGFloat = 0

    private let items: [Item]
    private let limit: Int
    private let edge: VerticalEdge
    private let overflowTitle: (Int) -> String
    private let card: (Item) -> Card

    /// `items` come in rank order; the stack does not reorder them.
    public init(
        _ items: [Item], limit: Int = 3, edge: VerticalEdge, overflowTitle: @escaping (Int) -> String,
        @ViewBuilder card: @escaping (Item) -> Card,
    ) {
        self.items = items
        self.limit = limit
        self.edge = edge
        self.overflowTitle = overflowTitle
        self.card = card
    }

    public var body: some View {
        let visible = showsAll ? items : Array(items.prefix(limit))
        VStack(alignment: .trailing, spacing: CockpitNoticeLayout.spacing) {
            if edge == .bottom {
                overflow(hidden: items.count - visible.count)
            }
            // All notices may be taller than the window: they scroll then, and the button that folds
            // them back stays in reach. One scroll view at the cards' width and height keeps the cards'
            // state and leaves the tiles beside the stack to the pointer.
            ScrollView {
                cards(visible).onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
            .scrollClipDisabled()
            .frame(width: CockpitNoticeLayout.width)
            .frame(maxHeight: contentHeight)
            if edge == .top {
                overflow(hidden: items.count - visible.count)
            }
        }
        .animation(CockpitMotion.standard(reduceMotion: reduceMotion), value: visible.map(\.id))
        .onChange(of: items.count <= limit) { _, fits in
            if fits {
                showsAll = false
            }
        }
    }

    private func cards(_ visible: [Item]) -> some View {
        VStack(alignment: .trailing, spacing: CockpitNoticeLayout.spacing) {
            ForEach(visible) { item in
                card(item).transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
    }

    @ViewBuilder
    private func overflow(hidden: Int) -> some View {
        if hidden > 0 {
            CockpitNoticeOverflowButton(overflowTitle(hidden)) { showsAll = true }
        } else if showsAll, items.count > limit {
            CockpitNoticeOverflowButton(String(localized: "Weniger zeigen", bundle: .main)) { showsAll = false }
        }
    }
}
