import CockpitInboxFeature
import DesignSystem
import SwiftUI

enum WorkspaceScrollCoordinate {
    static let name = "workspace-session-scroll"
}

struct LiveTerminalTileSurface: View {
    let session: WorkspaceSession
    let runtime: WorkspaceSessionRuntime?
    let viewportSize: CGSize
    var keyboardFocusRequest: TerminalFocusRequest?

    @State private var ownerID = UUID()
    @State private var isInViewport = false
    @State private var isAttached = false

    var body: some View {
        content
            .onGeometryChange(for: TerminalViewportVisibility.Proximity.self) { proxy in
                TerminalViewportVisibility.proximity(
                    frame: proxy.frame(in: .named(WorkspaceScrollCoordinate.name)),
                    viewportSize: viewportSize,
                )
            } action: { proximity in
                // Only viewport entry and leaving the runway change attachment state. Pixel
                // movement must not rebuild a terminal's visibility subtree on every scroll frame,
                // and a tile scrolled just past the edge keeps its renderer instead of tearing
                // down Metal and replaying its output when it comes back.
                let attaches = proximity == .visible || (isInViewport && proximity == .near)
                guard isInViewport != attaches else { return }
                isInViewport = attaches
            }
            .task(id: attachmentRequest) {
                guard !Task.isCancelled else { return }
                synchronizeAttachment()
                await retryWhileDetached()
            }
            .onDisappear(perform: detach)
    }

    @ViewBuilder
    private var content: some View {
        if let runtime, isAttached {
            InteractiveTerminalSurface(
                runtime: runtime,
                ownerID: ownerID,
                keyboardFocusRequest: keyboardFocusRequest,
            )
            .id(ObjectIdentifier(runtime))
            .id(ownerID)
            .terminalFileDrop(runtime: runtime)
            // Text must not touch the tile border or run under its rounded corners.
            .padding(CockpitSpacing.small)
            .background(CockpitColors.terminal)
            .accessibilityLabel("Live-Terminal für \(session.session)")
            .terminalAccessibilitySnapshot(session: session, runtime: runtime)
            .terminalWorkRestrictionNotice(accountID: session.accountID, sessionID: session.id)
            .claudeAPITranscript(session: session, lifecycle: runtime.lifecycle)
        } else {
            TerminalSurfacePlaceholder(
                session: session,
                runtime: runtime,
                isInViewport: isInViewport,
            )
        }
    }

    private var attachmentRequest: AttachmentRequest {
        AttachmentRequest(isInViewport: isInViewport, requiresRestore: runtime?.requiresRestore ?? false)
    }

    private func synchronizeAttachment() {
        guard isInViewport else {
            detach()
            return
        }
        guard let runtime, !runtime.requiresRestore else {
            isAttached = false
            return
        }
        // A focused view or a recycled lazy-grid tile can still own the shared
        // terminal surface for one render pass. Claim it atomically so a
        // visible tile never remains on the placeholder after that transition.
        isAttached = runtime.transferAttachment(to: ownerID)
    }

    /// A visible tile that could not claim its surface tries again for a while instead of staying
    /// on the placeholder until something else changes.
    private func retryWhileDetached() async {
        for _ in 0 ..< 10 {
            guard isInViewport, !isAttached, let runtime, !runtime.requiresRestore else { return }
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            synchronizeAttachment()
        }
    }

    private func detach() {
        if let keyboardFocusRequest {
            TerminalKeyboardFocusIntents.shared.cancel(keyboardFocusRequest)
        }
        runtime?.detach(ownerID: ownerID)
        isAttached = false
    }
}

private struct AttachmentRequest: Equatable {
    let isInViewport: Bool
    let requiresRestore: Bool
}
