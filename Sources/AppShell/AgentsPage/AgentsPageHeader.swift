import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

/// The one head of the Agents page (TC#134): title, the orchestrator's state named once, mode, and the
/// few actions. Coral marks only "Fortsetzen" while paused. With the rail hidden its counts stand here.
struct AgentsPageHeader<MenuItems: View>: View {
    let controller: OrchestrationController
    let resume: () async -> Void
    let openDetails: () -> Void
    /// Nil while the rail shows them itself.
    let counts: AgentsPageCounts?
    let railShown: Bool
    let toggleRail: () -> Void
    @ViewBuilder let menu: () -> MenuItems

    var body: some View {
        HStack(spacing: 12) {
            Text(String(localized: "Agenten", bundle: .main))
                .font(.system(size: 24, weight: .black, design: .rounded))
                .foregroundStyle(CockpitSignal.paper).lineLimit(1).fixedSize()
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { status; modePills }
                status
            }
            Spacer(minLength: 8)
            if let counts {
                Button(action: toggleRail) { AgentsPageCountStrip(counts: counts) }
                    .buttonStyle(CockpitIconButtonStyle())
                    .help(String(localized: "Lage zeigen", bundle: .main))
            }
            pauseButton
            iconButton(String(localized: "Einstellungen", bundle: .main), "slider.horizontal.3", action: openDetails)
            Menu(content: menu) { icon("ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(String(localized: "Weitere Aktionen", bundle: .main))
            iconButton(
                railShown
                    ? String(localized: "Lage-Schiene ausblenden", bundle: .main)
                    : String(localized: "Lage-Schiene einblenden", bundle: .main),
                "sidebar.trailing", action: toggleRail,
            )
            .accessibilityAddTraits(railShown ? [.isToggle, .isSelected] : .isToggle)
        }
        .frame(height: 68)
    }

    private var status: some View {
        HStack(spacing: 6) {
            if controller.isEvaluating {
                ProgressView().scaleEffect(0.4).frame(width: 12, height: 12).tint(CockpitSignal.working)
                Text(String(localized: "Orchestrator bewertet gerade", bundle: .main))
                    .foregroundStyle(CockpitSignal.workingText)
            } else {
                Circle().fill(controller.isPaused ? CockpitSignal.action : CockpitSignal.done)
                    .frame(width: 8, height: 8).accessibilityHidden(true)
                Text(controller.isPaused
                    ? String(localized: "Orchestrator pausiert", bundle: .main)
                    : String(localized: "Orchestrator aktiv", bundle: .main))
                    .foregroundStyle(controller.isPaused ? CockpitSignal.actionText : CockpitSignal.paper)
            }
        }
        .font(.caption.weight(.semibold)).lineLimit(1).fixedSize()
        .padding(.horizontal, 10).frame(height: 24)
        .background(CockpitSignal.surfaceRaised, in: Capsule())
        .help(details)
        .accessibilityElement(children: .combine)
    }

    private var modePills: some View {
        HStack(spacing: 8) {
            Text(controller.state.settings.mode.title)
                .font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.paper).lineLimit(1).fixedSize()
                .padding(.horizontal, 10).frame(height: 24)
                .overlay { Capsule().strokeBorder(CockpitSignal.secondary.opacity(0.5)) }
            if controller.state.settings.confirmsYesNoAutomatically {
                OrchestrationYoloBadge(keepsSensitive: controller.state.settings.yoloKeepsSensitiveQuestions)
            }
        }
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

    private func iconButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { icon(symbol) }
            .buttonStyle(CockpitIconButtonStyle()).help(title).accessibilityLabel(title)
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 14, weight: .semibold)).foregroundStyle(CockpitSignal.paper)
            .frame(width: CockpitLayout.minimumInteractiveSize, height: CockpitLayout.minimumInteractiveSize)
            .background(CockpitSignal.surfaceRaised, in: Circle())
            .contentShape(Circle())
    }

    /// The model that actually answered last and when it last checked, as the pill's help.
    private var details: String {
        let selection = controller.state.settings.modelStrategy.selection
        var parts = [
            controller.lastCoordinatorCall?.model
                ?? selection.map { [$0.model, $0.reasoningEffort].compactMap(\.self).joined(separator: " · ") }
                ?? String(localized: "Codex-Standard", bundle: .main),
        ]
        if let checked = controller.lastCheckedAt {
            parts.append(String(
                localized: "geprüft \(checked.formatted(date: .omitted, time: .shortened))", bundle: .main,
            ))
        }
        return parts.joined(separator: " · ")
    }
}

struct AgentsPageCounts: Equatable {
    var blocked = 0
    var waiting = 0
    var running = 0
    var finished = 0
}

/// The rail's counts in one line, for the head of a page whose rail is hidden.
struct AgentsPageCountStrip: View {
    let counts: AgentsPageCounts

    var body: some View {
        HStack(spacing: 10) {
            if counts.blocked > 0 {
                entry(String(localized: "Blockiert", bundle: .main), counts.blocked, urgent: true)
            }
            entry(String(localized: "Wartet auf dich", bundle: .main), counts.waiting, urgent: true)
            entry(String(localized: "Läuft", bundle: .main), counts.running)
            entry(String(localized: "Fertig heute", bundle: .main), counts.finished)
        }
        .padding(.horizontal, 12).frame(height: CockpitLayout.minimumInteractiveSize)
        .background(CockpitSignal.surface, in: Capsule())
        .overlay { Capsule().strokeBorder(CockpitSignal.stroke) }
        .contentShape(Capsule())
    }

    private func entry(_ title: String, _ count: Int, urgent: Bool = false) -> some View {
        HStack(spacing: 5) {
            AgentsCountBadge(count: count, urgent: urgent)
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(CockpitSignal.secondary).lineLimit(1)
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}
