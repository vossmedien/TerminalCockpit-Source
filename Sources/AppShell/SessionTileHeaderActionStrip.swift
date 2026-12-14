import DesignSystem
import Foundation
import SwiftUI

struct SessionTileHeaderActionStrip: View {
    let session: WorkspaceSession
    let actions: ProjectSessionActions

    var body: some View {
        SessionTileAccountButton(session: session, action: actions.changeAccount)
        VoiceInputButton(
            isRecording: actions.isDictating,
            canDictate: actions.canDictate,
            action: actions.dictate,
        )
        SessionSummaryButton(action: actions.summarize)
            .accessibilityIdentifier("session-summary-\(session.id.rawValue.uuidString)")
        InstructionIndicatorButton(snapshot: session.instructions)
        SessionTileMoreActionsButton(
            session: session,
            actions: actions,
            includesDictation: false,
        )
    }
}

struct SessionTileNarrowActionStrip: View {
    let session: WorkspaceSession
    let actions: ProjectSessionActions

    var body: some View {
        HStack(spacing: CockpitSpacing.xSmall) {
            SessionSummaryButton(action: actions.summarize)
                .accessibilityIdentifier("session-summary-\(session.id.rawValue.uuidString)")
            InstructionIndicatorButton(snapshot: session.instructions)
            SessionTileMoreActionsButton(
                session: session,
                actions: actions,
                includesDictation: true,
            )
        }
    }
}

/// The session's account as a one-click entry to switching account or provider.
struct SessionTileAccountButton: View {
    let session: WorkspaceSession
    let action: () -> Void

    var body: some View {
        chip(session.account, help: String(localized: "Modell/Anbieter wechseln", bundle: .main))
    }

    private func chip(_ title: String, help: String) -> some View {
        Button(action: action) {
            Label(title, systemImage: "person.crop.circle.badge.checkmark").lineLimit(1)
        }
        .labelStyle(.titleAndIcon)
        .buttonStyle(CockpitInlineButtonStyle())
        .foregroundStyle(CockpitSignal.secondary)
        .help(help)
        .accessibilityLabel(help)
    }
}

struct SessionSummaryButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "text.badge.star")
        }
        .buttonStyle(CockpitInlineButtonStyle())
        .help("Letzte Arbeiten zusammenfassen")
        .accessibilityLabel("Letzte Arbeiten zusammenfassen")
    }
}
