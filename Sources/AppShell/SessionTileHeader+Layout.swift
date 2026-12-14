import DesignSystem
import SwiftUI

extension SessionTileHeader {
    @ViewBuilder
    func header(for width: CGFloat) -> some View {
        let mode = SessionTileHeaderPresentation.mode(for: width)
        VStack(alignment: .leading, spacing: SessionTileHeaderPresentation.rowSpacing) {
            if width >= SessionTileHeaderPresentation.wideMinimumWidth {
                identityRow {
                    modelControl
                    accountControl
                    largeViewButton
                }
                HStack(spacing: CockpitSpacing.small) {
                    branch
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    controlRow(for: mode)
                        .fixedSize(horizontal: true, vertical: false)
                }
            } else {
                identityRow { largeViewButton }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: CockpitSpacing.small) { modelControl; accountControl }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 2) { modelControl; accountControl }
                }
                controls(for: mode)
                branch
            }
        }
        .controlSize(.small)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private func identityRow(@ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: CockpitSpacing.small) {
            dragHandle
            identity
                .layoutPriority(2)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            trailing()
        }
        .contentShape(.rect)
        .gesture(moveGesture)
    }

    @ViewBuilder
    private var branch: some View {
        if let branches {
            SessionBranchBadge(controller: branches, path: session.path)
        }
    }

    private func controls(for mode: SessionTileHeaderMode) -> some View {
        ScrollView(.horizontal) {
            controlRow(for: mode)
        }
        .scrollIndicators(.hidden)
    }

    private func controlRow(for mode: SessionTileHeaderMode) -> some View {
        let presentation = presentationStatus
        return HStack(spacing: CockpitSpacing.xSmall) {
            status(for: mode, presentation: presentation)
            SessionQuestionShortIDBadge(sessionID: session.id)
            SessionRoleBadge(sessionID: session.id)
            SessionWaveBadge(
                sessionID: session.id,
                providerTitle: RuntimeProviderCatalog.title(RuntimeProviderDescriptor.provider(for: session)),
                statusTitle: presentation.title,
            )
            SessionHostBadge(sessionID: session.id)
            if let lock = CockpitStopScope.lock(
                session: session.id, project: session.projectID, latch: CockpitScopeStopLatch.shared,
            ) {
                ScopeStopLockBadge(scope: lock)
            } else {
                SessionBackgroundBadge(sessionID: session.id)
            }
            SessionChecklistBadge(sessionID: session.id)
            SessionGoalButton(control: sessionActions.goalControl, sessionID: session.id)
            attentionDetails(presentation: presentation)
            attentionAction(presentation: presentation)
            if mode == .full {
                handoffOrigin
            }
            Spacer(minLength: CockpitSpacing.small)
            VoiceInputButton(
                isRecording: sessionActions.isDictating, canDictate: sessionActions.canDictate,
                action: sessionActions.dictate,
            )
            SessionSummaryButton(action: sessionActions.summarize)
                .accessibilityIdentifier("session-summary-\(session.id.rawValue.uuidString)")
            InstructionIndicatorButton(snapshot: session.instructions)
            SessionTileMoreActionsButton(session: session, actions: sessionActions, includesDictation: false)
        }
        .labelStyle(mode == .full ? HeaderControlLabelStyle.expanded : .compact)
        .environment(\.sessionRuntimeRunning, runtime?.lifecycle.isRunning == true)
    }

    /// Dragging the header's free space moves the tile; buttons and menus keep their clicks.
    var moveGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(SessionTileMoveHandler.coordinateSpace))
            .updating($isMoving) { _, moving, _ in moving = true }
            .onChanged { moveHandler?.changed(session.id, $0) }
            .onEnded { moveHandler?.ended(session.id, $0) }
    }
}
