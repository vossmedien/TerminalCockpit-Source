import DesignSystem
import SwiftUI

/// Search stays inside the captured conversation; typing never starts a network or disk read.
struct CockpitChatSearchBar: View {
    @Binding var query: String
    let position: Int
    let count: Int
    let move: (Int) -> Void
    var submit: (() -> Void)?
    var focusesOnAppear = false
    /// Hides a search row that is shown on demand.
    var close: (() -> Void)?
    @FocusState private var isFocused: Bool

    private var hasMatches: Bool {
        count >= 1
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(CockpitSignal.secondary)
            TextField("Im Verlauf suchen …", text: $query)
                .textFieldStyle(.plain).accessibilityIdentifier("chat.history.search")
                .focused($isFocused)
                .onSubmit {
                    if let submit {
                        submit()
                    } else {
                        move(1)
                    }
                }
            if !query.isEmpty {
                Text(hasMatches ? "\(position + 1) von \(count)" : "Keine Treffer")
                    .font(.caption.monospacedDigit()).foregroundStyle(CockpitSignal.secondary).fixedSize()
                Button("Vorherige Nachricht", systemImage: "chevron.up") { move(-1) }
                    .help(String(localized: "Vorherige Nachricht", bundle: .main)).disabled(!hasMatches)
                Button("Nächste Nachricht", systemImage: "chevron.down") { move(1) }
                    .help(String(localized: "Nächste Nachricht", bundle: .main)).disabled(!hasMatches)
                Button("Suche leeren", systemImage: "xmark.circle.fill") { query = "" }
                    .help(String(localized: "Suche leeren", bundle: .main))
                    .accessibilityIdentifier("chat.history.search.reset")
            }
            if let close {
                Button("Suche schließen", systemImage: "xmark", action: close)
                    .help(String(localized: "Suche schließen", bundle: .main)).keyboardShortcut(.cancelAction)
            }
        }
        .labelStyle(.iconOnly).buttonStyle(CockpitIconButtonStyle())
        .padding(.leading, CockpitSpacing.small).padding(.trailing, CockpitSpacing.xSmall)
        .padding(.vertical, 2)
        .background(
            CockpitSignal.surfaceRaised,
            in: RoundedRectangle(cornerRadius: CockpitSignal.rowRadius, style: .continuous),
        )
        .overlay { CockpitSignalOutline(radius: CockpitSignal.rowRadius) }
        .onAppear {
            if focusesOnAppear {
                isFocused = true
            }
        }
    }
}
