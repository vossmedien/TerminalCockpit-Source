import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

/// Head of the orchestrator card (Signal, TC#53): tile, name, status, mode and YOLO, the model line,
/// and the actions. Coral marks only "Fortsetzen", the one main action while paused.
struct OrchestrationHeader: View {
    let controller: OrchestrationController
    let resume: () async -> Void
    let openDetails: () -> Void
    var switchSessions: (() -> Void)?
    @Binding var showsChat: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: CockpitSpacing.medium) {
                identity
                Spacer(minLength: 12)
                actions
            }
            VStack(alignment: .leading, spacing: 10) {
                identity
                actions
            }
            // Narrower still: the actions scroll instead of being clipped by the card.
            VStack(alignment: .leading, spacing: 10) {
                identity
                ScrollView(.horizontal) { actions }.scrollIndicators(.never)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .controlSize(.regular)
    }

    private var identity: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkle")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(CockpitSignal.review)
                .frame(width: 40, height: 40)
                .background(
                    CockpitSignal.review.opacity(0.16),
                    in: RoundedRectangle(cornerRadius: 13, style: .continuous),
                )
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(String(localized: "Orchestrator", bundle: .main))
                        .font(.cockpitSignal(.title2)).foregroundStyle(CockpitSignal.paper)
                        .lineLimit(1).fixedSize()
                        .accessibilityAddTraits(.isHeader)
                    statusLine
                }
                Text(details).font(.caption).foregroundStyle(CockpitSignal.secondary)
                    .lineLimit(1).truncationMode(.middle).help(details)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            pauseButton
            Button(action: openDetails) {
                Label(String(localized: "Einstellungen", bundle: .main), systemImage: "slider.horizontal.3")
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            Button { showsChat.toggle() } label: {
                Label(String(localized: "Chat", bundle: .main), systemImage: "bubble.left.and.text.bubble.right")
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle(selected: showsChat))
            .accessibilityAddTraits(showsChat ? [.isToggle, .isSelected] : .isToggle)
            .keyboardShortcut("k", modifiers: [.command, .shift])
            .help(showsChat
                ? String(localized: "Chat mit dem Orchestrator ausblenden (⇧⌘K)", bundle: .main)
                : String(localized: "Chat mit dem Orchestrator einblenden (⇧⌘K)", bundle: .main))
            if let switchSessions {
                Menu {
                    Button(String(localized: "Mehrere Sessions wechseln …", bundle: .main), action: switchSessions)
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(
                            width: CockpitLayout.minimumInteractiveSize,
                            height: CockpitLayout.minimumInteractiveSize,
                        )
                        .background(CockpitSignal.surfaceRaised, in: Circle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(String(localized: "Weitere Aktionen", bundle: .main))
            }
        }
        .fixedSize()
    }

    /// Paused: coral "Fortsetzen", the page's one main action; active: a calm "Pausieren" capsule.
    @ViewBuilder private var pauseButton: some View {
        let button = Button {
            let wasPaused = controller.isPaused
            if !wasPaused {
                CockpitRunningSessionMemory.recordExplicitOrchestrationPause()
            }
            Task {
                if wasPaused {
                    await resume()
                } else {
                    await controller.pause()
                }
            }
        } label: {
            Label(
                controller.isPaused
                    ? String(localized: "Fortsetzen", bundle: .main) : String(localized: "Pausieren", bundle: .main),
                systemImage: controller.isPaused ? "play.fill" : "pause.fill",
            )
        }
        .disabled(!controller.state.settings.enabled)
        if controller.isPaused {
            button.buttonStyle(CockpitSignalActionButtonStyle())
        } else {
            button.buttonStyle(CockpitSignalCapsuleButtonStyle())
        }
    }

    private var statusLine: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                if controller.isEvaluating {
                    ProgressView().controlSize(.mini).tint(CockpitSignal.working)
                    Text(String(localized: "bewertet gerade", bundle: .main))
                        .foregroundStyle(CockpitSignal.workingText)
                } else {
                    Circle().fill(controller.isPaused ? CockpitSignal.action : CockpitSignal.done)
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                    Text(controller.isPaused
                        ? String(localized: "Pausiert", bundle: .main) : String(localized: "Aktiv", bundle: .main))
                        .foregroundStyle(controller.isPaused ? CockpitSignal.actionText : CockpitSignal.paper)
                }
            }
            .pill(fill: CockpitSignal.surfaceRaised)
            Text(controller.state.settings.mode.title)
                .foregroundStyle(CockpitSignal.paper)
                .pill(outline: CockpitSignal.secondary.opacity(0.5))
            if controller.state.settings.confirmsYesNoAutomatically {
                OrchestrationYoloBadge(keepsSensitive: controller.state.settings.yoloKeepsSensitiveQuestions)
            }
        }
        .font(.caption.weight(.semibold))
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    /// The configured or last answering model and when it last checked; the counts sit in the situation bar.
    private var details: String {
        var parts = [coordinatorTitle]
        if let checked = controller.lastCheckedAt {
            parts.append(String(
                localized: "geprüft \(checked.formatted(date: .omitted, time: .shortened))",
                bundle: .main,
            ))
        }
        return parts.joined(separator: " · ")
    }

    /// The model that actually answered last (routine or escalated), otherwise the configured one.
    private var coordinatorTitle: String {
        let selection = controller.state.settings.modelStrategy.selection
        let configured = selection.map { [$0.model, $0.reasoningEffort].compactMap(\.self).joined(separator: " · ") }
            ?? String(localized: "Codex-Standard", bundle: .main)
        guard let last = controller.lastCoordinatorCall else { return configured }
        if last.escalated {
            return String(localized: "\(last.model) · eskaliert", bundle: .main)
        }
        if let selection, !last.model.localizedCaseInsensitiveContains(selection.model) {
            return String(localized: "\(last.model) · Routine", bundle: .main)
        }
        return configured
    }
}

private extension View {
    func pill(fill: Color = .clear, outline: Color? = nil) -> some View {
        padding(.horizontal, 9).frame(height: 22)
            .background {
                Capsule().fill(fill).overlay { Capsule().strokeBorder(outline ?? .clear) }
            }
    }
}
