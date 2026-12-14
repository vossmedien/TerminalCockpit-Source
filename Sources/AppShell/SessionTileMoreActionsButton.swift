import AppKit
import CockpitInboxFeature
import DesignSystem
import Foundation
import ReleaseChannelFeature
import SwiftUI

struct SessionTileMoreActionsButton: View {
    let session: WorkspaceSession
    let actions: ProjectSessionActions
    let includesDictation: Bool

    @State private var isPresented = false
    @Environment(\.sessionTileMoveHandler) private var moveHandler
    @Environment(\.sessionStatusExplainer) private var statusExplainer
    @Environment(\.scopeStop) private var scopeStop
    @Environment(\.sessionProjectMoveActions) private var projectMove

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Label(String(localized: "Session", bundle: .main), systemImage: "ellipsis")
                .labelStyle(.iconOnly)
        }
        .buttonStyle(CockpitIconButtonStyle(isActive: isPresented))
        .foregroundStyle(.secondary)
        .help(String(localized: "Einstellungen, Prozess beenden oder neu starten, Kachel schließen", bundle: .main))
        .accessibilityLabel(String(localized: "Session", bundle: .main))
        .cockpitPopover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
                actionRow("Session minimieren", "minus.rectangle", actions.minimize)
                actionRow("Letzte Arbeiten zusammenfassen", "text.badge.star", actions.summarize)
                if let scheduleAction = actions.scheduleAction {
                    actionRow(
                        String(localized: "Aktion planen …", bundle: .main),
                        "calendar.badge.plus",
                        scheduleAction,
                    )
                }
                if let reviewChanges = actions.reviewChanges {
                    actionRow(
                        String(localized: "Änderungen prüfen …", bundle: .main),
                        "arrow.triangle.branch",
                        reviewChanges,
                    )
                }
                Divider()
                sectionTitle(String(localized: "Einstellungen", bundle: .main))
                identityActions
                capabilityActions
                if includesDictation {
                    actionRow(
                        String(localized: "Diktat …", bundle: .main),
                        "mic",
                        actions.dictate,
                        isEnabled: actions.canDictate,
                    )
                }
                if let moveHandler {
                    Divider()
                    sectionTitle(String(localized: "Position", bundle: .main))
                    SessionTilePositionRow(sessionID: session.id, handler: moveHandler) { isPresented = false }
                }
                Divider()
                sectionTitle(String(localized: "Rolle und Farbe", bundle: .main))
                SessionRoleEditor(sessionID: session.id)
                Divider()
                sectionTitle(String(localized: "Modus", bundle: .main))
                SessionAgentModeMenu(session: session) { isPresented = false }
                if let statusExplainer {
                    Divider()
                    sectionTitle(String(localized: "Warum dieser Status?", bundle: .main))
                    SessionStatusExplanationView(lines: statusExplainer.explain(session))
                }
                Divider()
                sectionTitle(String(localized: "Prozess", bundle: .main))
                scopeStopAction
                SessionProcessActions(session: session, actions: actions) { isPresented = false }
                if let keyboardDiagnostics = actions.keyboardDiagnostics {
                    Divider()
                    TerminalKeyboardDiagnosticSection(controller: keyboardDiagnostics)
                }
            }
            .padding(CockpitSpacing.small)
            .frame(width: 290)
        }
    }

    /// A stopped tile is resumed here, beside its process actions; a restart alone does not lift it.
    @ViewBuilder
    private var scopeStopAction: some View {
        if let lock = CockpitStopScope.lock(
            session: session.id, project: session.projectID, latch: CockpitScopeStopLatch.shared,
        ) {
            actionRow(String(localized: "Fortsetzen", bundle: .main), "lock.open") { scopeStop.resume(lock) }
        } else {
            actionRow(String(localized: "Session stoppen …", bundle: .main), "stop.fill") {
                scopeStop.request(.session(session.id, includesWorkers: true), session.session)
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            .padding(.horizontal, CockpitSpacing.small).padding(.top, 2)
    }

    @ViewBuilder
    private var identityActions: some View {
        actionRow(
            String(localized: "Modell/Anbieter wechseln …", bundle: .main),
            "arrow.triangle.swap",
            actions.changeAccount,
        )
        if let projectMove {
            actionRow("Projekt wechseln …", "folder.badge.arrow.forward") { projectMove.present(session) }
        }
        if session.needsWorkingDirectoryRepair {
            actionRow(
                String(localized: "Startverzeichnis reparieren …", bundle: .main),
                "folder.badge.gearshape",
                actions.repairWorkingDirectory,
            )
        }
    }

    @ViewBuilder
    private var capabilityActions: some View {
        actionRow(
            String(localized: "Berechtigungen …", bundle: .main),
            session.permissions.sandboxMode.symbol,
            actions.changePermissions,
        )
        actionRow(String(localized: "Memory Pack …", bundle: .main), session.memory.scope.symbol, actions.changeMemory)
    }

    private func actionRow(
        _ title: String,
        _ systemImage: String,
        _ action: @escaping () -> Void,
        isEnabled: Bool = true,
    ) -> some View {
        Button {
            isPresented = false
            action()
        } label: {
            Label(title, systemImage: systemImage)
                .frame(
                    maxWidth: .infinity,
                    minHeight: CockpitLayout.minimumInteractiveSize,
                    alignment: .leading,
                )
                .padding(.horizontal, CockpitSpacing.small)
        }
        .buttonStyle(CockpitRowButtonStyle())
        .disabled(!isEnabled)
    }
}

/// The deciding sources of the tile's state, as selectable small text.
struct SessionStatusExplanationView: View {
    let lines: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(lines, id: \.self) { Text($0) }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, CockpitSpacing.small)
        .copyableText(lines.joined(separator: "\n"))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(localized: "Warum dieser Status?", bundle: .main))
        .accessibilityValue(lines.joined(separator: ". "))
    }
}

extension View {
    /// Copying through the context menu instead of `.textSelection`: selectable text is a platform view on
    /// macOS, and a label or `.help` on it went through the label override that overflowed the stack
    /// when an accessibility client read it (TC#397).
    func copyableText(_ text: String) -> some View {
        contextMenu {
            Button(String(localized: "Kopieren", bundle: .main)) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
    }
}
