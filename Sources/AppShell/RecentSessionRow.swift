import DesignSystem
import Foundation
import ReleaseChannelFeature
import SessionFeature
import SwiftUI
import UsageFeature

struct RecentSessionRow: View {
    let session: WorkspaceSession
    let runtime: WorkspaceSessionRuntime?
    let reference: ProjectSessionReference?
    let usageState: AccountUsageState?
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: CockpitSpacing.large) {
                    identity
                    Spacer(minLength: CockpitSpacing.medium)
                    metadata
                    actionLabel
                }
                VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
                    identity
                    HStack {
                        metadata
                        Spacer()
                        actionLabel
                    }
                }
            }
            .padding(CockpitSpacing.large)
            .contentShape(.rect)
        }
        .buttonStyle(CockpitRowButtonStyle())
        .cockpitSignalSurface()
        .accessibilityLabel("\(session.session), Projekt \(session.project)")
        .accessibilityValue(accessibilityValue)
        .accessibilityHint(String(localized: "Öffnet die fokussierte Terminalansicht", bundle: .main))
        .samplesTerminalAttention(runtime)
    }

    private var identity: some View {
        HStack(spacing: CockpitSpacing.medium) {
            Image(systemName: "terminal")
                .font(.headline)
                .foregroundStyle(CockpitSignal.paper)
                .frame(width: 34, height: 34)
                .background(CockpitSignal.surfaceRaised, in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(session.session)
                    .font(.headline)
                    .lineLimit(1)
                Label(session.project, systemImage: "folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(spacing: CockpitSpacing.small) {
                    Label(identityPresentation.branch, systemImage: "arrow.triangle.branch")
                    Text("·")
                    Text(identityPresentation.context)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(identityPresentation.context)
                if let originPresentation {
                    Label(originPresentation.title, systemImage: originPresentation.symbol)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(originPresentation.detail)
                }
            }
        }
    }

    private var metadata: some View {
        VStack(alignment: .trailing, spacing: CockpitSpacing.xSmall) {
            CockpitStatusBadge(
                title: presentationStatus.title,
                systemImage: presentationStatus.systemImage,
                color: presentationStatus.color,
            )
            HStack(spacing: CockpitSpacing.xSmall) {
                Text(session.account)
                Text("·")
                Text(session.model)
                Text("·")
                Text(session.displayedActivityAt, style: .relative)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var actionLabel: some View {
        Label(String(localized: "Öffnen", bundle: .main), systemImage: "arrow.up.left.and.arrow.down.right")
            .labelStyle(.iconOnly)
            .font(.headline)
            .foregroundStyle(CockpitSignal.paper)
            .frame(width: CockpitLayout.minimumInteractiveSize, height: CockpitLayout.minimumInteractiveSize)
            .accessibilityHidden(true)
    }

    var presentationStatus: SessionTilePresentationStatus {
        let terminalAttention = SessionTerminalAttentionSnapshot.current(for: runtime)
        return SessionTilePresentationStatus.resolve(
            activity: runtime?.activity ?? session.activity,
            isProcessRunning: runtime?.lifecycle.isRunning == true,
            isRendererActive: runtime?.attachedOwnerID != nil,
            restoration: session.restoration,
            usageState: usageState,
            lifecycleState: runtime?.lifecycle.state,
            canRestart: runtime?.lifecycle.canRestart == true,
            terminalSnapshot: terminalAttention.text,
            workingDirectory: session.path,
            catalogReference: reference,
            missingWorktree: CockpitRemovedWorktrees.missing[session.id],
        )
    }

    private var identityPresentation: RecentSessionIdentityPresentation {
        RecentSessionIdentityPresentation.resolve(reference: reference)
    }

    private var originPresentation: ThreadOriginPresentation? {
        reference.map { ThreadOriginPresentation.resolve($0) }
    }

    private var accessibilityValue: String {
        [
            String(localized: "Status \(presentationStatus.title)", bundle: .main),
            String(localized: "Account \(session.account)", bundle: .main),
            String(localized: "Modell \(session.model)", bundle: .main),
            String(localized: "Branch \(identityPresentation.branch)", bundle: .main),
            String(localized: "Kontext \(identityPresentation.context)", bundle: .main),
            originPresentation?.detail,
            String(localized: "Zuletzt verwendet \(session.displayedActivityAt.formatted())", bundle: .main),
        ]
        .compactMap(\.self)
        .joined(separator: ". ")
    }
}

struct RecentSessionIdentityPresentation: Equatable {
    let branch: String
    let context: String

    static func resolve(reference: ProjectSessionReference?) -> Self {
        guard let reference else {
            return Self(
                branch: String(localized: "nicht geladen", bundle: .main),
                context: String(localized: "Kontext nicht geladen", bundle: .main),
            )
        }
        let branch = reference.branch?.trimmingCharacters(in: .whitespacesAndNewlines)
        let context = reference.lastTask.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self(
            branch: branch.flatMap { $0.isEmpty ? nil : $0 }
                ?? String(localized: "kein Branch gemeldet", bundle: .main),
            context: context.isEmpty
                ? String(localized: "Kein letzter Aufgabenkontext gemeldet", bundle: .main)
                : context,
        )
    }
}
