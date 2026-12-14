import DesignSystem
import SwiftUI

extension View {
    /// `popover(isPresented:arrowEdge:)` as a raised Signal card (`cockpitSignalPopover`). It lives in
    /// AppShell, not DesignSystem: SwiftUI emits this popover's implementation into the calling module,
    /// so a wrapper in DesignSystem left its opaque type descriptor module-internal while AppShell
    /// referenced it, and the release archives of candidates 1865 and 1867 failed to link.
    func cockpitPopover(
        isPresented: Binding<Bool>, arrowEdge: Edge = .top, @ViewBuilder content: @escaping () -> some View,
    ) -> some View {
        popover(isPresented: isPresented, arrowEdge: arrowEdge) { content().cockpitSignalPopover() }
    }
}
