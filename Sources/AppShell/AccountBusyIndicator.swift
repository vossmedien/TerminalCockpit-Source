import SwiftUI

/// The small progress mark beside a running check or save: 16 pt, the size `controlSize(.small)` gave,
/// without the system control size Signal replaces.
struct AccountBusyIndicator: View {
    /// 16 pt matches `.small`; 10 pt the former `.mini` in a tile head.
    var size: CGFloat = 16

    var body: some View {
        ProgressView()
            .scaleEffect(size / 32)
            .frame(width: size, height: size)
    }
}
