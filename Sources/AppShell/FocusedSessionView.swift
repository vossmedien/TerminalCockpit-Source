import CockpitInboxFeature
import DesignSystem
import Foundation
import ReleaseChannelFeature
import SessionFeature
import SwiftUI
import UsageFeature

struct FocusedSessionView: View {
    @Environment(\.sessionBranchController) private var branches
    let session: WorkspaceSession
    let runtime: WorkspaceSessionRuntime?
    let reference: ProjectSessionReference?
    let usageState: AccountUsageState?
    let ownerID: UUID
    let dismiss: () -> Void
    let sessionActions: ProjectSessionActions

    var body: some View {
        VStack(spacing: CockpitSpacing.medium) {
            header
            SessionConnectionStrip(sessionID: session.id)
            SessionSubagentStrip(sessionID: session.id)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            terminal
        }
        .padding(CockpitSpacing.large)
        .background(CockpitColors.window)
        .samplesTerminalAttention(runtime)
        .onExitCommand(perform: dismiss)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Fokussierte Session", bundle: .main))
        .accessibilityValue(accessibilityValue)
    }

    @ViewBuilder
    private var terminal: some View {
        if let runtime {
            InteractiveTerminalSurface(
                runtime: runtime,
                ownerID: ownerID,
                focusesOnAppear: true,
            )
            .id(ObjectIdentifier(runtime))
            .id(ownerID)
            .terminalFileDrop(runtime: runtime)
            .padding(CockpitSpacing.small)
            .background(CockpitColors.terminal)
            .cockpitSignalSurface()
            .accessibilityLabel("Interaktives Terminal für \(session.session)")
            .terminalAccessibilitySnapshot(session: session, runtime: runtime)
            .terminalWorkRestrictionNotice(accountID: session.accountID, sessionID: session.id)
            .claudeAPITranscript(session: session, lifecycle: runtime.lifecycle)
        } else {
            TerminalSurfacePlaceholder(
                session: session,
                runtime: nil,
                isInViewport: true,
            )
            .cockpitSignalSurface()
        }
    }

    /// Board `Fokus` / `Regeln` ("Kopf einer Fokusansicht"): back capsule, identity and status on the
    /// left; capsules, a separator and the symbol buttons on the right; rare actions in the ··· menu.
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: CockpitSpacing.small) {
                backButton
                sessionIdentity
                attentionMetadata
                Spacer(minLength: CockpitSpacing.medium)
                capsules
                separator
                symbolButtons
            }
            VStack(alignment: .leading, spacing: CockpitSpacing.small) {
                HStack(spacing: CockpitSpacing.small) {
                    backButton
                    Spacer(minLength: CockpitSpacing.small)
                    symbolButtons
                }
                sessionIdentity
                ScrollView(.horizontal) {
                    HStack(spacing: CockpitSpacing.small) {
                        attentionMetadata
                        capsules
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
        .padding(.horizontal, CockpitSpacing.large)
        .padding(.vertical, CockpitSpacing.medium)
        .cockpitSignalSurface()
    }

    private var backButton: some View {
        Button(String(localized: "Übersicht", bundle: .main), systemImage: "chevron.backward", action: dismiss)
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            .fixedSize()
            .keyboardShortcut(.escape, modifiers: [])
            .help(String(localized: "Zur Übersicht", bundle: .main))
            .accessibilityLabel(String(localized: "Zur Übersicht", bundle: .main))
    }

    /// A 1 × 18 pt line in `stroke` between the capsules and the symbol buttons (board `Regeln`).
    private var separator: some View {
        Rectangle()
            .fill(CockpitSignal.stroke)
            .frame(width: 1, height: 18)
            .padding(.horizontal, CockpitSpacing.xSmall)
            .accessibilityHidden(true)
    }

    /// Ending and closing stay visible here; the menu holds them too.
    private var processButtons: some View {
        HStack(spacing: CockpitSpacing.small) {
            if runtime?.lifecycle.isRunning == true {
                Button(
                    String(localized: "Prozess beenden", bundle: .main),
                    systemImage: "stop.circle",
                    action: sessionActions.stop,
                )
                .help(String(localized: "Prozess beenden", bundle: .main))
            } else {
                Button(
                    String(localized: "Prozess neu starten", bundle: .main), systemImage: "arrow.clockwise",
                    action: sessionActions.retryLocalProcess,
                )
                .help(String(localized: "Prozess neu starten", bundle: .main))
            }
            Button(String(localized: "Beenden und schließen", bundle: .main), systemImage: "xmark.rectangle") {
                sessionActions.closeTile()
                dismiss()
            }
            .help(String(localized: "Beenden und schließen", bundle: .main))
        }
        .labelStyle(.iconOnly)
        .buttonStyle(CockpitIconButtonStyle())
    }

    /// Who this is, quieter than the actions: monogram, "Projekt · Session", then one meta line.
    private var sessionIdentity: some View {
        HStack(spacing: CockpitSpacing.small) {
            CockpitMonogram(project: session.project, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: CockpitSpacing.small) {
                    Text(verbatim: "\(session.project) · \(session.session)")
                        .font(.cockpitSignal(.headline))
                        .foregroundStyle(CockpitSignal.paper)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    SessionRoleBadge(sessionID: session.id)
                }
                HStack(spacing: CockpitSpacing.small) {
                    configurationLine
                    if let branches {
                        SessionBranchBadge(controller: branches, path: session.path)
                    }
                    threadOrigin
                }
                .lineLimit(1)
            }
            .help(session.path)
        }
        .frame(minWidth: 0, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var configurationLine: some View {
        Text(verbatim: "\(session.account) · " + (SessionRuntimeMonitor.shared.info(for: session.id)?.label
                ?? "\(session.model) · \(session.reasoning)"))
            .font(.caption)
            .foregroundStyle(CockpitSignal.secondary)
            .help(configurationHelp)
            .accessibilityLabel(configurationHelp)
    }

    private var attentionMetadata: some View {
        HStack(spacing: CockpitSpacing.small) {
            CockpitStatusBadge(
                title: presentationStatus.title,
                systemImage: presentationStatus.systemImage,
                color: presentationStatus.color,
            )
            // The one badge shape (`CockpitSignalBadge`): 22 pt capsule on `surfaceRaised`.
            .padding(.horizontal, CockpitSpacing.small)
            .frame(height: CockpitSignalBadge.height)
            .background(Capsule().fill(CockpitSignal.surfaceRaised))
            .fixedSize()
            .help(presentationStatus.detail ?? presentationStatus.title)
            attentionAction
            if let origin = session.handoffOrigin {
                HandoffOriginBadge(origin: origin)
            }
        }
    }
}

extension FocusedSessionView {
    /// Goal and summary: the capsule group of the header.
    private var capsules: some View {
        HStack(spacing: CockpitSpacing.small) {
            SessionGoalButton(control: sessionActions.goalControl, sessionID: session.id)
            SessionSummaryButton(action: sessionActions.summarize)
        }
        .font(.callout)
        .fixedSize()
    }

    private var symbolButtons: some View {
        HStack(spacing: CockpitSpacing.small) {
            processButtons
            VoiceInputButton(
                isRecording: sessionActions.isDictating,
                canDictate: sessionActions.canDictate,
                action: sessionActions.dictate,
            )
            InstructionIndicatorButton(snapshot: session.instructions)
            SessionTileMoreActionsButton(
                session: session,
                actions: sessionActions,
                includesDictation: false,
            )
            .environment(\.sessionRuntimeRunning, runtime?.lifecycle.isRunning == true)
        }
        .font(.callout)
        .fixedSize()
    }

    @ViewBuilder
    private var attentionAction: some View {
        if let action = actionableAttention {
            Button(
                action: { perform(action) },
                label: { Label(action.title, systemImage: action.systemImage) },
            )
            .labelStyle(.titleAndIcon)
            .buttonStyle(CockpitInlineButtonStyle())
            .help(action.title)
            .accessibilityHint(action.accessibilityHint)
        }
    }

    private var actionableAttention: SessionTilePresentationStatus.Action? {
        FocusedSessionStatusResolver.actionableAction(for: presentationStatus)
    }

    @ViewBuilder
    private var threadOrigin: some View {
        if let reference {
            let presentation = ThreadOriginPresentation.resolve(reference)
            Label(presentation.title, systemImage: presentation.symbol)
                .font(.caption.weight(.medium))
                .foregroundStyle(CockpitSignal.secondary)
                .lineLimit(1)
                .help(presentation.detail)
                .accessibilityLabel(String(localized: "Thread-Herkunft", bundle: .main))
                .accessibilityValue(presentation.detail)
        }
    }

    private var accessibilityValue: String {
        [
            AccessibilityPresentation.tileValue(session: session, usage: usageState),
            String(localized: "Status \(presentationStatus.title)", bundle: .main),
            presentationStatus.detail.map {
                String(localized: "Ursache \($0)", bundle: .main)
            },
            actionableAttention.map {
                String(localized: "Verfügbare Aktion \($0.title)", bundle: .main)
            },
            reference.map { ThreadOriginPresentation.resolve($0).detail },
        ]
        .compactMap(\.self)
        .joined(separator: ". ")
    }

    private var configurationHelp: String {
        String(
            localized: "Account \(session.account), Modell \(session.model), Reasoning \(session.reasoning).",
            bundle: .main,
        )
            + " "
            + String(localized: "Weitere Konfiguration über Session konfigurieren.", bundle: .main)
    }
}
