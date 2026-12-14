import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import OrchestrationFeature
import PersistenceAPI
import SessionFeature
import SwiftUI
import UsageFeature

struct SessionTileHeader: View {
    let session: WorkspaceSession
    let runtime: WorkspaceSessionRuntime?
    let sessionCatalog: WorkspaceSessionCatalogController
    let usageState: AccountUsageState?
    let sessionActions: ProjectSessionActions
    let projects: [PersistedProject]
    let presentationStatus: SessionTilePresentationStatus
    let reviewTerminal: () -> Void

    @State private var showsAttentionDetails = false
    @State private var headerWidth: CGFloat = 0
    /// True while the header's move gesture runs; resets without an end when SwiftUI cancels it.
    @GestureState var isMoving = false
    @Environment(\.sessionStatusProvider) private var statusProvider
    @Environment(\.orchestrationController) private var orchestration
    @Environment(\.sessionTileMoveHandler) var moveHandler
    @Environment(\.sessionBranchController) var branches

    var body: some View {
        let usesWideLayout = headerWidth >= SessionTileHeaderPresentation.wideMinimumWidth
        header(for: headerWidth)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { proxy in
                Self.layoutBucketWidth(for: proxy.size.width)
            } action: { headerWidth = $0 }
            .padding(.horizontal, CockpitSpacing.large)
            .padding(.vertical, SessionTileHeaderPresentation.verticalInset)
            .frame(height: usesWideLayout ? SessionTileHeaderPresentation.wideHeight : SessionTileLayout.headerHeight)
            .onChange(of: isMoving) { _, moving in
                guard !moving else { return }
                // A normal release has ended the drag already; only a cancelled one is still open then.
                let id = session.id, stoppedAt = ContinuousClock.now
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(150))
                    moveHandler?.cancelled(id, stoppedAt)
                }
            }
    }

    private static func layoutBucketWidth(for width: CGFloat) -> CGFloat {
        guard width.isFinite else { return 0 }
        if width >= SessionTileHeaderPresentation.fullMinimumWidth {
            return SessionTileHeaderPresentation.fullMinimumWidth
        }
        if width >= SessionTileHeaderPresentation.wideMinimumWidth {
            return SessionTileHeaderPresentation.wideMinimumWidth
        }
        if width >= SessionTileHeaderPresentation.compactMinimumWidth {
            return SessionTileHeaderPresentation.compactMinimumWidth
        }
        return 0
    }
}

extension SessionTileHeader {
    var largeViewButton: some View {
        Button(
            String(localized: "Großansicht öffnen", bundle: .main),
            systemImage: "arrow.up.left.and.arrow.down.right",
        ) {
            reviewTerminal()
        }
        .labelStyle(.iconOnly)
        .buttonStyle(CockpitIconButtonStyle())
        .help(String(localized: "Großansicht öffnen", bundle: .main))
    }

    var identity: some View {
        VStack(alignment: .leading, spacing: 2) {
            projectIdentity
                .font(.caption2)
                .foregroundStyle(CockpitSignal.secondary)
            sessionMenu
                .font(.cockpitSignal(.callout, .bold))
                .foregroundStyle(CockpitSignal.paper)
                .help(session.session)
        }
        .lineLimit(1)
        .frame(minWidth: 0, alignment: .leading)
    }

    @ViewBuilder
    var modelControl: some View {
        if SessionRuntimeMonitor.shared.info(for: session.id) != nil {
            SessionRuntimeBadge(sessionID: session.id)
        } else {
            Button(action: sessionActions.changeAccount) {
                Label("\(session.model) · \(session.reasoning)", systemImage: "cpu")
            }
            .buttonStyle(CockpitInlineButtonStyle())
            .help(String(localized: "Modell/Anbieter wechseln", bundle: .main))
        }
    }

    var accountControl: some View {
        SessionAccountSwitchButton(accountName: session.account, action: sessionActions.changeAccount)
            .font(.caption)
    }

    private var sessionMenu: some View {
        ProjectSessionMenu(
            currentName: WorkspaceSessionTitles.tileTitle(session, orchestration: orchestration),
            currentProjectID: session.projectID,
            projects: projects,
            controller: sessionCatalog,
            actions: sessionActions,
        )
    }

    var dragHandle: some View {
        SessionTileDragHandle(sessionID: session.id.rawValue)
    }

    private var projectIdentity: some View {
        Label {
            Text(projectDisplayName)
        } icon: {
            CockpitMonogram(project: session.project, size: 12)
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .help(session.path)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AccessibilityPresentation.tileProject(project: session.project, path: session.path))
        .accessibilityAddTraits(.isStaticText)
    }

    @ViewBuilder
    func status(for mode: SessionTileHeaderMode, presentation: SessionTilePresentationStatus) -> some View {
        if !CockpitGlobalStopPolicy.shared.isStopped,
           !CockpitScopeStopLatch.shared.blocks(session: session.id, project: session.projectID),
           let resource = CockpitResourceComposition.shared.state(for: session.id) {
            CockpitStatusBadge(
                title: mode == .full ? resource.title : "", systemImage: resource.symbol,
                color: resource.kind == .unknown ? CockpitSignal.workingText : CockpitSignal.secondary,
            )
            .help(resource.title + " · " + resource.detail)
        } else if presentation.isOperational, let shared = statusProvider?(session.id) {
            let flag = CockpitReplyFlags.shared.label(for: session.id)
            let unread = CockpitSessionResults.shared.label(for: session.id)
            SessionStatusLabel(
                status: shared, font: .caption.weight(.medium), markSize: 10, showsWord: mode == .full, flag: flag,
                unread: unread,
            )
            .fixedSize(horizontal: true, vertical: false)
            .help([shared.title, flag, unread].compactMap(\.self).joined(separator: " · "))
        } else if mode == .full {
            CockpitStatusBadge(
                title: presentation.title,
                systemImage: presentation.systemImage,
                color: presentation.color,
            )
            .fixedSize(horizontal: true, vertical: false)
            .help(presentation.detail ?? presentation.title)
        } else {
            SessionTileNarrowStatus(status: presentation, origin: session.handoffOrigin)
        }
    }

    func attentionDetails(presentation: SessionTilePresentationStatus) -> some View {
        SessionTileAttentionDetailsButton(
            status: presentation,
            isPresented: $showsAttentionDetails,
            perform: { actionHandler(for: $0)() },
            systemCheck: sessionActions.systemCheck,
        )
    }

    @ViewBuilder
    func attentionAction(presentation: SessionTilePresentationStatus) -> some View {
        if let action = presentation.action {
            Button(action: actionHandler(for: action)) {
                Label(action.title, systemImage: action.systemImage)
                    .lineLimit(1)
            }
            .buttonStyle(CockpitInlineButtonStyle())
            .help(action.title)
            .accessibilityHint(action.accessibilityHint)
        }
    }

    @ViewBuilder
    var handoffOrigin: some View {
        if let origin = session.handoffOrigin {
            HandoffOriginBadge(origin: origin)
        }
    }

    private var projectDisplayName: String {
        guard let project = projects.first(where: { $0.id == session.projectID }),
              let relative = SessionWorkingDirectoryPath.relativeDisplayPath(
                  session.path,
                  projectRoot: project.canonicalPath,
              )
        else { return session.project }
        return "\(session.project) · \(relative)"
    }

    private func actionHandler(for action: SessionTilePresentationStatus.Action) -> () -> Void {
        switch action {
        case .authenticate: sessionActions.authenticate
        case .repairRestore: sessionActions.repairWorkingDirectory
        case .reviewTrust: reviewTerminal
        case .resumeGoal: { runtime?.confirmGoalResumePrompt() }
        case .trustClaudeFolder: { runtime?.confirmClaudeTrustPrompt() }
        case .retryLocalProcess: sessionActions.retryLocalProcess
        case .reconnect: sessionActions.reconnect
        case .closeTile: sessionActions.closeTile
        }
    }
}
