import SwiftUI

/// The session search as the toolbar's last item, right after the actions. `.searchable` placed it
/// on its own: centred it stranded the actions in the middle, at the trailing edge macOS added a
/// flexible space before it and the actions ended up centred again (1210, 1212).
struct SessionSearchField: View {
    @Binding var text: String
    var focus: FocusState<Bool>.Binding
    /// Off while a single session fills the window; the search filters the grid.
    let isEnabled: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(String(localized: "Sessions suchen", bundle: .main), text: $text)
                .textFieldStyle(.plain)
                .focused(focus)
                .onExitCommand {
                    text = ""
                    focus.wrappedValue = false
                }
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Suche leeren", bundle: .main))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .frame(width: 260)
        .background(.quaternary.opacity(0.6), in: Capsule())
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.5)
    }
}
