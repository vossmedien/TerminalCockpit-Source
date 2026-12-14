import SwiftUI

/// The wait before a switch: names the step, shows how long it has been waiting and, while it waits for
/// a running source turn, offers to continue without waiting instead of blocking for five minutes
/// (29.10.2026).
///
/// The elapsed time is not polled: a few one-shot updates mark the milestones. A periodic redraw in the
/// app shell is reserved for the usage freshness row (ADR 0043, `check-ui-thread-io.sh`).
struct PreviewWaitStatus: View {
    let startedAt: Date
    let waitsForSourceTurn: Bool
    let canSkipWaiting: Bool
    let skip: () -> Void

    @State private var elapsed: TimeInterval = 0

    /// Long enough to see the normal case finish, short enough not to feel stuck.
    static let skipAfter: TimeInterval = 10
    /// Coarse on purpose: each value is one redraw, not a running clock.
    static let milestones: [TimeInterval] = [1, 3, 5, 10, 20, 30, 60, 120, 180, 240, 300]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProgressView()
                Text(Self.headline(elapsed: elapsed, waitsForSourceTurn: waitsForSourceTurn)).font(.callout)
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
            if canSkipWaiting, Self.offersSkip(elapsed: elapsed, waitsForSourceTurn: waitsForSourceTurn) {
                Button(String(localized: "Ohne Abwarten fortfahren", bundle: .main), action: skip)
                    .controlSize(.small)
            }
        }
        .task(id: startedAt) {
            for milestone in Self.milestones where milestone > 0 {
                let waited = Date().timeIntervalSince(startedAt)
                let remaining = milestone - waited
                guard remaining > 0 else { continue }
                try? await Task.sleep(for: .seconds(remaining))
                guard !Task.isCancelled else { return }
                elapsed = milestone
            }
        }
    }

    /// The step and the waited milestone, in one line the user can act on.
    static func headline(elapsed: TimeInterval, waitsForSourceTurn: Bool) -> String {
        let seconds = Int(max(0, elapsed).rounded(.down))
        if waitsForSourceTurn {
            return String(localized: "Wartet auf den Quellenturn, seit \(seconds) s", bundle: .main)
        }
        return String(localized: "Kontext lesen … seit \(seconds) s", bundle: .main)
    }

    /// Only a running source turn can be skipped; reading the transcript cannot.
    static func offersSkip(elapsed: TimeInterval, waitsForSourceTurn: Bool) -> Bool {
        waitsForSourceTurn && elapsed >= skipAfter
    }

    private var detail: String {
        waitsForSourceTurn
            ? String(localized: "Ein laufender Quellturn wird gemäß deiner Auswahl abgewartet.", bundle: .main)
            : String(localized: "Der Verlauf der Quellsession wird gelesen.", bundle: .main)
    }
}
