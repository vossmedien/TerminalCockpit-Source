import CoreDomain
import DesignSystem
import OrchestrationFeature
import SwiftUI

extension CockpitRootView {
    /// The project's bound lead no longer matches this chat: close it, or retire the binding so a new
    /// lead with its own thread takes over. The old session, history and Goal stay intact.
    func projectLeadUnavailable(_ target: CockpitProjectLeadChatTarget) -> some View {
        VStack(spacing: 0) {
            CockpitSignalEmptyState(
                String(localized: "Projekt-Lead wurde geändert", bundle: .main),
                systemImage: "person.crop.circle.badge.exclamationmark",
                message: String(
                    localized: "Chat schließen und den aktuell gebundenen Lead öffnen. Der Entwurf bleibt erhalten.",
                    bundle: .main,
                ),
            )
            // Sheet foot: Cancel (Esc) left of the one main action; Return stays free, it retires a binding.
            HStack(spacing: CockpitSpacing.small) {
                Spacer()
                Button("Schließen") { pendingProjectLeadChat = nil }
                    .buttonStyle(CockpitSignalCapsuleButtonStyle()).keyboardShortcut(.cancelAction)
                Button("Lead neu initiieren") {
                    Task {
                        await reinitiateProjectLead(target.project.id)
                        pendingProjectLeadChat = nil
                    }
                }
                .buttonStyle(CockpitSignalActionButtonStyle())
                .help("Der bisherige Lead bleibt mit Verlauf und Goal erhalten; ein neuer Lead übernimmt.")
            }
            .padding(20)
        }
        .frame(minWidth: 500, minHeight: 300)
    }

    /// Frees the project for a new lead; the next maintenance cycle starts one while the project works.
    func reinitiateProjectLead(_ projectID: ProjectID) async {
        guard let controller = orchestration, let binding = controller.projectLead(for: projectID) else { return }
        do {
            try await controller.retireObsoleteProjectLead(binding) {
                guard controller.projectLead(for: projectID) == binding else { throw ProjectLeadBindingError.invalid }
            }
            scheduleAutomaticProjectLeadAdoption()
        } catch {
            CockpitOrchestrationLog.logger.error(
                "project lead reinitiation \(projectID.rawValue, privacy: .public): \(error.localizedDescription)",
            )
        }
    }
}
