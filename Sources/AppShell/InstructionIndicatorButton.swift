import CockpitInboxFeature
import DesignSystem
import Foundation
import InstructionFeature
import SwiftUI

struct InstructionIndicatorButton: View {
    let snapshot: InstructionSnapshot
    @State private var liveSnapshot: InstructionSnapshot
    @State private var showsDetails = false

    init(snapshot: InstructionSnapshot) {
        self.snapshot = snapshot
        _liveSnapshot = State(initialValue: snapshot)
    }

    var body: some View {
        Button(
            action: { showsDetails.toggle() },
            label: {
                Image(systemName: symbol)
                    .font(.body.weight(.medium))
                    .symbolRenderingMode(.hierarchical)
                    .contentTransition(.symbolEffect(.replace))
            },
        )
        .buttonStyle(CockpitIconButtonStyle(isActive: isHighlighted))
        .foregroundStyle(color)
        .help(summary)
        .accessibilityLabel(summary)
        .accessibilityHint(String(
            localized: "Öffnet Quellen, Gültigkeit und Aktualität der Codex-Instruktionen",
            bundle: .main,
        ))
        .cockpitPopover(isPresented: $showsDetails, arrowEdge: .bottom) {
            InstructionSourcesPopover(snapshot: liveSnapshot)
        }
        .task(id: monitorIdentity) { await monitor() }
    }
}

private extension InstructionIndicatorButton {
    var symbol: String {
        if liveSnapshot.hasWarning {
            return "exclamationmark.triangle.fill"
        }
        if liveSnapshot.loadedCount > 0 {
            return "doc.text.fill"
        }
        if liveSnapshot.detectedCount > 0 {
            return "doc.badge.ellipsis"
        }
        return "doc"
    }

    var color: Color {
        if liveSnapshot.hasWarning {
            return CockpitSignal.role(.review)
        }
        if liveSnapshot.loadedCount > 0 {
            return CockpitSignal.role(.done)
        }
        return CockpitSignal.secondary
    }

    var isHighlighted: Bool {
        liveSnapshot.hasWarning || liveSnapshot.detectedCount > 0 || liveSnapshot.loadedCount > 0
    }

    var summary: String {
        if liveSnapshot.hasWarning {
            return String(localized: "Codex-Instruktionen benötigen Aufmerksamkeit", bundle: .main)
        }
        if liveSnapshot.loadedCount > 0 {
            return liveSnapshot.loadedCount == 1
                ? String(localized: "1 Instruktionsquelle von Codex geladen", bundle: .main)
                : String(
                    localized: "\(liveSnapshot.loadedCount) Instruktionsquellen von Codex geladen",
                    bundle: .main,
                )
        }
        if liveSnapshot.detectedCount > 0 {
            return liveSnapshot.isRuntimeVerified
                ? String(localized: "Instruktionsdatei erkannt, aber nicht von Codex geladen", bundle: .main)
                : String(localized: "Instruktionsdatei erkannt; Laufzeit noch nicht verifiziert", bundle: .main)
        }
        return liveSnapshot.isRuntimeVerified
            ? String(localized: "Keine Instruktionsquelle von Codex geladen", bundle: .main)
            : String(localized: "Keine Instruktionsdatei erkannt", bundle: .main)
    }

    var monitorIdentity: String {
        let verification = snapshot.verification?.verifiedAt.timeIntervalSince1970.description ?? "unverified"
        return ([snapshot.projectRoot, snapshot.workingDirectory, verification] + snapshot.watchedDirectories)
            .joined(separator: "|")
    }

    @MainActor
    func monitor() async {
        liveSnapshot = snapshot
        // Abfrageschleife: Ereignis mit Rückfall; der Takt ist nur das Sicherheitsnetz, in Ruhe gering.
        while !Task.isCancelled {
            let paths = liveSnapshot.watchedDirectories + liveSnapshot.sources.map(\.path)
            let watcher = InstructionDirectoryMonitor(paths: paths)
            var receivedEvent = false
            for await _ in watcher.events() {
                guard !Task.isCancelled else {
                    watcher.cancel()
                    return
                }
                receivedEvent = true
                liveSnapshot = await InstructionSnapshotLoader.refresh(liveSnapshot)
                break
            }
            watcher.cancel()
            if !receivedEvent {
                return
            }
        }
    }
}
