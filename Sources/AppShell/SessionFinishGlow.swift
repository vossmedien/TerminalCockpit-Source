import CockpitInboxFeature
import SwiftUI

extension View {
    /// A short glow when a session's work ends without a problem; nothing with "Reduce Motion".
    func sessionFinishGlow(_ status: SessionStatus) -> some View {
        modifier(SessionFinishGlow(status: status))
    }
}

private struct SessionFinishGlow: ViewModifier {
    let status: SessionStatus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var glowing = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(glowing ? 1.35 : 1)
            .background {
                Circle().fill(Color.blue.opacity(glowing ? 0.35 : 0)).scaleEffect(glowing ? 2.6 : 1)
                    .blur(radius: glowing ? 3 : 0)
            }
            .onChange(of: status) { old, new in
                guard !reduceMotion, SessionStatus.finished(from: old, to: new) else { return }
                withAnimation(.spring(duration: 0.35, bounce: 0.45)) { glowing = true }
                withAnimation(.easeOut(duration: 0.9).delay(0.45)) { glowing = false }
            }
    }
}
