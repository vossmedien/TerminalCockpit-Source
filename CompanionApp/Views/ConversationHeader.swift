import SwiftUI

/// The head of a conversation in its recipient's colour, so nobody writes to the wrong one. The
/// native back button and its swipe stay; the bar is only transparent above the colour.
struct ConversationHeader<Content: View>: View {
    let title: String
    let fill: Color
    let onFill: Color
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title).font(.signal(.largeTitle)).lineLimit(2).minimumScaleFactor(0.6)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("conversation.title")
            content
        }
        .foregroundStyle(onFill)
        .padding(.horizontal, 16).padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            UnevenRoundedRectangle(bottomLeadingRadius: 32, bottomTrailingRadius: 32, style: .continuous)
                .fill(fill).ignoresSafeArea(edges: .top)
        }
    }
}

extension View {
    /// A conversation takes the whole screen: the tabs and the shared bar step aside for its own field.
    func conversationChrome(onFill: Color) -> some View {
        navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            .toolbar(.hidden, for: .tabBar)
            .tint(onFill)
    }
}
