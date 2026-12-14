import CockpitInboxFeature
import DesignSystem
import Foundation
import SwiftUI

struct BackgroundSessionPanel: View {
    static let defaultIsExpanded = false

    let sessions: [WorkspaceSession]
    let runtimeStore: WorkspaceSessionRuntimeStore
    let reopen: (WorkspaceSession) -> Void
    let stop: (WorkspaceSession) -> Void
    let cleanup: (WorkspaceSession) -> Void
    let cleanupStopped: ([WorkspaceSession]) -> Void
    /// Open right away when nothing else is on screen, so reopening takes one click.
    var startsExpanded = BackgroundSessionPanel.defaultIsExpanded

    @State private var isExpanded: Bool?
    @State private var pendingCleanup: WorkspaceSession?
    @State private var confirmsBulkCleanup = false

    var body: some View {
        DisclosureGroup(isExpanded: Binding(
            get: { isExpanded ?? startsExpanded },
            set: { isExpanded = $0 },
        )) {
            VStack(spacing: 0) {
                ForEach(sessions) { session in
                    Divider()
                    sessionRow(session)
                }
            }
        } label: {
            panelHeader
        }
        .padding(CockpitSpacing.medium)
        .cockpitSignalSurface()
        .confirmationDialog(
            String(localized: "Geschlossene Kachel entfernen?", bundle: .main),
            isPresented: cleanupConfirmation,
        ) {
            Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) { pendingCleanup = nil }
            Button(String(localized: "Aus Cockpit entfernen", bundle: .main), role: .destructive) {
                guard let pendingCleanup else { return }
                cleanup(pendingCleanup)
                self.pendingCleanup = nil
            }
        } message: {
            Text(
                String(
                    localized: "Die lokale Kachel und ihre Wiederherstellungsreferenz werden entfernt. ",
                    bundle: .main,
                )
                    + String(localized: "Der Codex-Thread und der Projektordner bleiben unverändert.", bundle: .main),
            )
        }
        .confirmationDialog(
            "Beendete Kacheln bereinigen?",
            isPresented: $confirmsBulkCleanup,
        ) {
            Button(String(localized: "Abbrechen", bundle: .main), role: .cancel) {}
            Button(
                stoppedSessions.count == 1
                    ? String(localized: "1 Kachel entfernen", bundle: .main)
                    : String(localized: "\(stoppedSessions.count) Kacheln entfernen", bundle: .main),
                role: .destructive,
            ) {
                cleanupStopped(stoppedSessions)
            }
        } message: {
            Text(
                String(
                    localized: "Alle beendeten, geschlossenen Kacheln werden aus dem Cockpit entfernt. ",
                    bundle: .main,
                )
                    + String(localized: "Codex-Threads und Projektordner bleiben unverändert.", bundle: .main),
            )
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(sessions.count) geschlossene Kacheln")
    }

    private var panelHeader: some View {
        HStack(spacing: CockpitSpacing.medium) {
            Image(systemName: "rectangle.stack.badge.minus")
                .font(.headline)
                .foregroundStyle(CockpitSignal.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text("Geschlossene Kacheln")
                    .font(.cockpitSignal(.headline))
                    .foregroundStyle(CockpitSignal.paper)
                Text("\(runningSessions.count) laufen weiter · \(stoppedSessions.count) beendet")
                    .font(.caption)
                    .foregroundStyle(CockpitSignal.secondary)
            }
            Spacer(minLength: CockpitSpacing.medium)
            Button("Beendete bereinigen", systemImage: "trash") {
                confirmsBulkCleanup = true
            }
            .buttonStyle(CockpitSignalCapsuleButtonStyle())
            .fixedSize()
            .disabled(stoppedSessions.isEmpty)
            .help(String(localized: "Beendete Kacheln lokal entfernen; Codex-Threads bleiben erhalten", bundle: .main))
        }
        .contentShape(.rect)
    }

    private func sessionRow(_ session: WorkspaceSession) -> some View {
        let isRunning = isRunning(session)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: CockpitSpacing.medium) {
                sessionIdentity(session)
                Spacer(minLength: CockpitSpacing.medium)
                sessionState(isRunning: isRunning)
                rowActions(session, isRunning: isRunning)
            }
            VStack(alignment: .leading, spacing: CockpitSpacing.small) {
                sessionIdentity(session)
                HStack {
                    sessionState(isRunning: isRunning)
                    Spacer()
                    rowActions(session, isRunning: isRunning)
                }
            }
        }
        .padding(.vertical, CockpitSpacing.small)
        .padding(.leading, CockpitSpacing.large)
    }

    private func sessionIdentity(_ session: WorkspaceSession) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(session.session)
                .font(.callout.weight(.medium))
                .foregroundStyle(CockpitSignal.paper)
                .lineLimit(1)
            Text(closedLine(session))
                .font(.caption)
                .foregroundStyle(CockpitSignal.secondary)
                .lineLimit(1)
        }
    }

    /// "Projekt · geschlossen vor 12 Min. · automatisch", so a tile closed a moment ago is found.
    private func closedLine(_ session: WorkspaceSession) -> String {
        guard let record = CockpitClosedTiles.record(for: session.id) else { return session.project }
        let ago = record.closedAt.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
        let closed = String(localized: "geschlossen \(ago)", bundle: .main)
        return record.automatic
            ? "\(session.project) · \(closed) · " + String(localized: "automatisch", bundle: .main)
            : "\(session.project) · \(closed)"
    }

    /// "In Arbeit" while the process still runs, a muted fact once it ended (board `Regeln`, roles).
    private func sessionState(isRunning: Bool) -> some View {
        CockpitSignalBadge(
            isRunning ? String(localized: "Läuft im Hintergrund", bundle: .main) : String(
                localized: "Beendet",
                bundle: .main,
            ),
            systemImage: isRunning ? "play.circle.fill" : "stop.circle",
            role: isRunning ? .working : .muted,
        )
        .fixedSize()
    }

    private func rowActions(_ session: WorkspaceSession, isRunning: Bool) -> some View {
        HStack(spacing: CockpitSpacing.small) {
            Button(String(localized: "Wieder öffnen", bundle: .main), systemImage: "rectangle.badge.plus") {
                reopen(session)
            }
            .accessibilityIdentifier("closed-session-reopen-\(session.id.rawValue.uuidString)")
            if isRunning {
                Button(String(localized: "Beenden", bundle: .main), systemImage: "stop.circle") {
                    stop(session)
                }
                .help(String(localized: "Lokalen Prozess beenden; die Kachel bleibt erhalten", bundle: .main))
            } else {
                // Destructive stays in the error role: the capsule style alone would paint it like "Wieder öffnen".
                Button(role: .destructive) {
                    pendingCleanup = session
                } label: {
                    Label(String(localized: "Entfernen", bundle: .main), systemImage: "trash")
                        .foregroundStyle(CockpitSignal.Role.error.text)
                }
                .help(String(localized: "Lokale Kachel entfernen; Codex-Thread bleibt erhalten", bundle: .main))
            }
        }
        .buttonStyle(CockpitSignalCapsuleButtonStyle())
        .fixedSize()
    }

    private var runningSessions: [WorkspaceSession] {
        sessions.filter(isRunning)
    }

    private var stoppedSessions: [WorkspaceSession] {
        sessions.filter { !isRunning($0) }
    }

    private func isRunning(_ session: WorkspaceSession) -> Bool {
        runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
    }

    private var cleanupConfirmation: Binding<Bool> {
        Binding(
            get: { pendingCleanup != nil },
            set: {
                if !$0 {
                    pendingCleanup = nil
                }
            },
        )
    }
}
