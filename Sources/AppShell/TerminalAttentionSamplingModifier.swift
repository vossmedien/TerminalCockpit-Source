import CockpitInboxFeature
import SwiftUI

/// Only a presented tile or focused surface needs the expensive terminal viewport projection.
@MainActor
private struct TerminalAttentionSamplingModifier: ViewModifier {
    let runtime: WorkspaceSessionRuntime?
    @State private var token = UUID()
    @State private var observed: TerminalAttentionSampler?

    func body(content: Content) -> some View {
        content
            .onAppear(perform: update)
            .onChange(of: runtime.map(ObjectIdentifier.init)) { _, _ in update() }
            .onDisappear {
                observed?.endObserving(token)
                observed = nil
            }
    }

    private func update() {
        let next = runtime?.attention
        guard observed !== next else { return }
        observed?.endObserving(token)
        observed = next
        next?.beginObserving(token)
    }
}

extension View {
    @MainActor
    func samplesTerminalAttention(_ runtime: WorkspaceSessionRuntime?) -> some View {
        modifier(TerminalAttentionSamplingModifier(runtime: runtime))
    }
}
