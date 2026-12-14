import CockpitInboxFeature
import CoreDomain
import DesignSystem
import Foundation
import PersistenceAPI
import SessionFeature
import SwiftUI
import UsageFeature

struct SessionTile: View {
    let session: WorkspaceSession
    let runtime: WorkspaceSessionRuntime?
    let sessionCatalog: WorkspaceSessionCatalogController
    let usageState: AccountUsageState?
    let sessionActions: ProjectSessionActions
    let projects: [PersistedProject]
    let viewportSize: CGSize
    let isSelected: Bool
    let select: () -> Void
    let focus: () -> Void
    let switchSession: () -> Void
    let interrupt: () -> Void

    @Environment(\.sessionTileResizeHandler) private var resizeHandler
    @Environment(\.sessionStatusProvider) var statusProvider
    @Environment(\.colorSchemeContrast) var contrast
    @State private var keyboardFocusRequest: TerminalFocusRequest?

    var body: some View {
        accessibleTile
            .samplesTerminalAttention(runtime)
            .onChange(of: isSelected) { _, selected in
                if !selected {
                    cancelKeyboardFocusRequest()
                }
            }
            .onChange(of: session.id) { _, _ in cancelKeyboardFocusRequest() }
            .onChange(of: session.accountID) { _, _ in cancelKeyboardFocusRequest() }
            .onChange(of: session.threadID) { _, _ in cancelKeyboardFocusRequest() }
            .onChange(of: runtime.map(ObjectIdentifier.init)) { previous, next in
                if previous != nil, previous != next {
                    cancelKeyboardFocusRequest()
                }
            }
            .onDisappear(perform: cancelKeyboardFocusRequest)
    }
}

private extension SessionTile {
    private var tileSurface: some View {
        let presentation = presentationStatus
        let color = resolvedStatusColor(for: presentation)
        return VStack(spacing: 0) {
            SessionTileHeader(
                session: session,
                runtime: runtime,
                sessionCatalog: sessionCatalog,
                usageState: usageState,
                sessionActions: sessionActions,
                projects: projects,
                presentationStatus: presentation,
                reviewTerminal: focus,
            )
            .layoutPriority(1)
            .background(color.opacity(contrast == .increased ? 0.18 : 0.10))
            SessionConnectionStrip(sessionID: session.id)
            SessionSubagentStrip(sessionID: session.id)
            ClaudePermissionBanner(session: session.id, title: session.session)
            Divider()
            Group {
                if CockpitScopeStopLatch.shared.blocks(session: session.id, project: session.projectID) {
                    ScopeStoppedTerminalBuffer(session: session, buffer: runtime?.lifecycle.snapshotText ?? "")
                } else {
                    LiveTerminalTileSurface(
                        session: session, runtime: runtime, viewportSize: viewportSize,
                        keyboardFocusRequest: isSelected ? keyboardFocusRequest : nil,
                    )
                }
            }
            .frame(minHeight: 0)
            .layoutPriority(-1)
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            RoundedRectangle(cornerRadius: CockpitRadius.tile, style: .continuous).fill(CockpitSignal.surface)
        }
        .overlay {
            // Selection is a paper outline, as on the Signal cards; coral stays reserved for "your turn".
            RoundedRectangle(cornerRadius: CockpitRadius.tile, style: .continuous)
                .strokeBorder(
                    isSelected ? CockpitSignal.paper : CockpitSignal.stroke, lineWidth: isSelected ? 2 : 1,
                )
        }
        .overlay {
            RoundedRectangle(cornerRadius: CockpitRadius.tile, style: .continuous)
                .strokeBorder(color.opacity(contrast == .increased ? 0.9 : 0.55), lineWidth: 1)
                .padding(isSelected ? 3 : 0)
                .allowsHitTesting(false)
        }
        .overlay {
            SessionTileResizeControls(sessionID: session.id)
        }
    }

    var interactiveTile: some View {
        tileSurface
            .contentShape(.rect)
            .onTapGesture(count: 2) {
                cancelKeyboardFocusRequest()
                select()
                focus()
            }
            .onTapGesture(perform: selectForTyping)
    }

    /// A single click selects the tile and hands keyboard input to its live terminal,
    /// so the grid can be used for typing without opening the focused view.
    func selectForTyping() {
        select()
        keyboardFocusRequest = TerminalKeyboardFocusIntents.shared.request(session: session, runtime: runtime)
    }

    func cancelKeyboardFocusRequest() {
        if let keyboardFocusRequest {
            TerminalKeyboardFocusIntents.shared.cancel(keyboardFocusRequest)
        }
        keyboardFocusRequest = nil
    }

    var menuTile: some View {
        interactiveTile
            .contextMenu {
                Button("Fokussieren", systemImage: "arrow.up.left.and.arrow.down.right") { focus() }
                Button("Session minimieren", systemImage: "minus.rectangle", action: sessionActions.minimize)
                Button(
                    String(localized: "Session wechseln …", bundle: .main),
                    systemImage: "arrow.left.arrow.right",
                    action: switchSession,
                )
                Button(
                    String(localized: "Neue Session", bundle: .main),
                    systemImage: "plus.rectangle.on.rectangle",
                    action: sessionActions.create,
                )
                Divider()
                Button(
                    String(localized: "Aktiven Turn unterbrechen", bundle: .main),
                    systemImage: "stop.circle",
                    action: interrupt,
                )
                .disabled(runtime?.lifecycle.state.isInteractive != true)
                Button(
                    String(localized: "Lokalen Prozess beenden", bundle: .main),
                    systemImage: "power",
                    action: sessionActions.stop,
                )
                .disabled(runtime?.lifecycle.isRunning != true)
                Divider()
                Button(
                    String(localized: "Modell/Anbieter wechseln …", bundle: .main),
                    systemImage: "arrow.triangle.swap",
                    action: sessionActions.changeAccount,
                )
                Button(
                    String(localized: "Berechtigungen …", bundle: .main),
                    systemImage: "checkmark.shield",
                    action: sessionActions.changePermissions,
                )
                Button(
                    "Letzte Arbeiten zusammenfassen",
                    systemImage: "text.badge.star",
                    action: sessionActions.summarize,
                )
                Button("Memory Pack …", systemImage: "brain", action: sessionActions.changeMemory)
                Button(String(localized: "Diktat …", bundle: .main), systemImage: "mic", action: sessionActions.dictate)
                    .disabled(!sessionActions.canDictate)
                if session.needsWorkingDirectoryRepair {
                    Button(
                        String(localized: "Startverzeichnis reparieren …", bundle: .main),
                        systemImage: "folder.badge.gearshape",
                        action: sessionActions.repairWorkingDirectory,
                    )
                }
                Divider()
                Button(
                    String(localized: "Beenden und schließen", bundle: .main),
                    systemImage: "xmark.rectangle",
                    action: sessionActions.closeTile,
                )
                Button(
                    String(localized: "Kachelgröße zurücksetzen", bundle: .main),
                    systemImage: "rectangle.compress.vertical",
                ) {
                    resizeHandler?.step(session.id, .standard)
                }
            }
    }

    var accessibleTile: some View {
        let presentation = presentationStatus
        return menuTile
            .accessibilityElement(children: .contain)
            .accessibilityLabel(AccessibilityPresentation.tileLabel(
                session: session,
                statusTitle: presentation.title,
            ))
            .accessibilityValue(accessibilityValue(for: presentation))
            .accessibilityHint(String(
                localized: "Leertaste oder Return öffnet die fokussierte Terminalansicht",
                bundle: .main,
            ))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityAction(named: "Fokussieren", focus)
            .accessibilityAction(named: "Session minimieren", sessionActions.minimize)
            .accessibilityAction(named: String(localized: "Session wechseln", bundle: .main), switchSession)
            .accessibilityAction(named: String(localized: "Neue Session", bundle: .main), sessionActions.create)
            .accessibilityAction(
                named: String(localized: "Beenden und schließen", bundle: .main),
                sessionActions.closeTile,
            )
    }

    var statusColor: Color {
        resolvedStatusColor(for: presentationStatus)
    }

    func resolvedStatusColor(for presentation: SessionTilePresentationStatus) -> Color {
        if presentation.isOperational, let status = statusProvider?(session.id) {
            return status.color
        }
        return presentation.color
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
            catalogReference: sessionCatalog.reference(for: session),
            scopeStopped: CockpitScopeStopLatch.shared.blocks(session: session.id, project: session.projectID),
            isRestoring: CockpitRestoreInFlight.showsProgress(for: session.id),
            missingWorktree: CockpitRemovedWorktrees.missing[session.id],
        )
    }

    var accessibilityValue: String {
        accessibilityValue(for: presentationStatus)
    }

    func accessibilityValue(for presentation: SessionTilePresentationStatus) -> String {
        [
            AccessibilityPresentation.tileValue(session: session, usage: usageState),
            presentation.detail.map {
                String(localized: "Ursache \($0)", bundle: .main)
            },
            presentation.action.map {
                String(localized: "Verfügbare Aktion \($0.title)", bundle: .main)
            },
        ]
        .compactMap(\.self)
        .joined(separator: ". ")
    }
}
