import CockpitInboxFeature
import CoreDomain
import DesignSystem
import ReleaseChannelFeature
import SwiftUI

/// Stopping and resuming a session or project from wherever it shows; the root composes both.
struct ScopeStopActions {
    var request: @MainActor (CockpitStopScope, String) -> Void = { _, _ in }
    var resume: @MainActor (CockpitStopScope) -> Void = { _ in }
}

extension EnvironmentValues {
    @Entry var scopeStop = ScopeStopActions()
}

@MainActor
extension CockpitStopScope {
    var stopOrigin: CockpitStopOrigin? {
        switch self {
        case let .project(id): CockpitScopeStopLatch.shared.stopOrigin(session: nil, project: id)
        case let .session(id, _): CockpitScopeStopLatch.shared.stopOrigin(session: id)
        }
    }

    /// The lock that holds this tile: its project's if the project is stopped, else its own.
    static func lock(session: SessionID, project: ProjectID, latch: CockpitScopeStopLatch) -> Self? {
        if latch.isStopped(project: project) {
            return .project(project)
        }
        return latch.isStopped(session: session) ? .session(session, includesWorkers: false) : nil
    }
}

/// "Stoppen" for a session or project: asks first, then stops it with its background work.
struct ScopeStopButton: View {
    let scope: CockpitStopScope
    let title: String
    @Environment(\.scopeStop) private var actions

    var body: some View {
        Button(role: .destructive) { actions.request(scope, title) } label: {
            Label(String(localized: "Stoppen", bundle: .main), systemImage: "stop.fill")
                .foregroundStyle(CockpitSignal.actionText)
        }
        .buttonStyle(CockpitSignalCapsuleButtonStyle())
        .help(String(
            localized: "Stoppt diesen Bereich samt Hintergrundprozessen; bleibt nach Neustart gestoppt.",
            bundle: .main,
        ))
    }
}

/// "Gestoppt · gesperrt" with its "Fortsetzen", wherever a stopped scope shows.
struct ScopeStopLockBadge: View {
    let scope: CockpitStopScope
    var compact = false
    @Environment(\.scopeStop) private var actions

    var body: some View {
        HStack(spacing: 6) {
            let title = Self.title(origin: scope.stopOrigin)
            // The narrow sidebar row keeps only the lock, so "Fortsetzen" stays fully readable.
            if compact {
                Image(systemName: "lock.fill")
                    .font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.secondary)
                    .frame(width: CockpitSignalBadge.height, height: CockpitSignalBadge.height)
                    .background(Capsule().fill(CockpitSignal.surfaceRaised))
                    .help(title).accessibilityLabel(title)
            } else {
                CockpitSignalBadge(title, systemImage: "lock.fill", role: .muted)
            }
            resumeButton
                .disabled(CockpitScopeStopCenter.shared.isStopping(scope))
                .help(scope.project == nil
                    ? String(
                        localized: "Öffnet diese ursprüngliche Session wieder; andere Sperren bleiben bestehen.",
                        bundle: .main,
                    )
                    : String(localized: "Hebt die Projektsperre auf, ohne etwas zu starten.", bundle: .main))
        }
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .contain)
    }

    /// A capsule; the narrow sidebar row takes a symbol button with the same label and help.
    @ViewBuilder
    private var resumeButton: some View {
        let label = String(localized: "Fortsetzen", bundle: .main)
        if compact {
            Button { actions.resume(scope) } label: {
                Image(systemName: "play.fill").font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(CockpitIconButtonStyle())
            .accessibilityLabel(label)
        } else {
            Button(label) { actions.resume(scope) }
                .buttonStyle(CockpitSignalCapsuleButtonStyle())
        }
    }

    static func title(origin: CockpitStopOrigin?) -> String {
        switch origin {
        case .user: String(localized: "Manuell gestoppt", bundle: .main)
        case .inactivity: String(localized: "Wegen Inaktivität angehalten", bundle: .main)
        case .control: String(localized: "Per Steuerung angehalten", bundle: .main)
        case nil: String(localized: "Angehalten · Stoppgrund unbekannt", bundle: .main)
        }
    }
}

/// The existing text buffer remains readable without attaching a renderer or starting a process.
struct ScopeStoppedTerminalBuffer: View {
    let session: WorkspaceSession
    let buffer: String
    @Environment(\.scopeStop) private var actions
    @State private var history = ""

    var body: some View {
        VStack(spacing: 0) {
            ScrollView([.vertical, .horizontal]) {
                Text(verbatim: buffer.isEmpty ? history : buffer)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(CockpitColors.terminalText.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(8)
            }
            .contentShape(.rect)
            .onTapGesture(perform: reopen)
            Button(action: reopen) {
                Label(String(localized: "Session wieder öffnen", bundle: .main), systemImage: "arrow.clockwise")
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            .disabled(!canReopen)
            .help(String(
                localized: "Globale und Projektsperren müssen zuerst separat aufgehoben werden.",
                bundle: .main,
            ))
            .padding(8)
        }
        .background(CockpitColors.terminal)
        .accessibilityLabel(String(localized: "Deaktivierter Verlauf von \(session.session)", bundle: .main))
        .task(id: session.threadKey) {
            history = ""
            guard buffer.isEmpty else { return }
            history = await (try? CockpitScopeStopCenter.shared.history(session)) ?? ""
        }
    }

    private func reopen() {
        guard canReopen else { return }
        actions.resume(.session(session.id, includesWorkers: false))
    }

    private var canReopen: Bool {
        !CockpitGlobalStopPolicy.shared.isStopped
            && !CockpitScopeStopLatch.shared.isStopped(project: session.projectID)
            && !CockpitScopeStopCenter.shared.blocksRestore(session: session.id, project: session.projectID)
    }
}
