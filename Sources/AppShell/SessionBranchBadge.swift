import CockpitInboxFeature
import DesignSystem
import Foundation
import SwiftUI

/// The session's branch as the one badge shape (`CockpitSignalBadge`, plain fact, no status colour).
struct SessionBranchBadge: View {
    let controller: CockpitSessionBranchController
    let path: String

    var body: some View {
        CockpitSignalBadge(title, systemImage: symbol, role: state.isObserved ? .neutral : .muted)
            .truncationMode(.middle)
            .help(details)
            .accessibilityValue(accessibilityDetails)
            .contextMenu {
                Button("Branch neu lesen", systemImage: "arrow.clockwise") {
                    Task { await controller.load(path: path, refresh: true) }
                }
            }
            .task(id: path) { await controller.load(path: path) }
    }

    private var state: CockpitSessionBranchController.State {
        controller.state(for: path)
    }

    private var status: CockpitSessionBranchStatus? {
        guard case let .observed(value) = state else { return nil }
        return value
    }

    private var title: String {
        switch state {
        case .unknown: String(localized: "Branch unbekannt", bundle: .main)
        case .loading: String(localized: "Branch wird gelesen …", bundle: .main)
        case .unavailable: String(localized: "Branch nicht verfügbar", bundle: .main)
        case let .observed(value): observedTitle(value)
        }
    }

    private var symbol: String {
        status?.linkedWorktree == true ? "arrow.triangle.branch" : "point.3.connected.trianglepath.dotted"
    }

    private var details: String {
        guard let status else { return title }
        var lines = [title]
        if let head = status.head, !head.isEmpty {
            lines.append("HEAD: \(head)")
        }
        if status.linkedWorktree == true {
            lines.append(String(localized: "Verknüpfter Git-Worktree", bundle: .main))
        }
        lines.append(status.observedAt.formatted(date: .abbreviated, time: .standard))
        return lines.joined(separator: "\n")
    }

    /// The tooltip without its first line, which the badge already reads as its label.
    private var accessibilityDetails: String {
        details.split(separator: "\n").dropFirst().joined(separator: ", ")
    }

    private func observedTitle(_ value: CockpitSessionBranchStatus) -> String {
        if let branch = value.branch, !branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return branch
        }
        // An empty/malformed branch is not an authoritative detached observation.
        guard value.branch == nil, let head = value.head, isObjectID(head) else {
            return String(localized: "Branch unbekannt", bundle: .main)
        }
        return "detached HEAD · \(head.prefix(12))"
    }

    private func isObjectID(_ value: String) -> Bool {
        [40, 64].contains(value.utf8.count) && value.utf8.allSatisfy {
            (48 ... 57).contains($0) || (65 ... 70).contains($0) || (97 ... 102).contains($0)
        }
    }
}

private extension CockpitSessionBranchController.State {
    var isObserved: Bool {
        if case .observed = self {
            return true
        }
        return false
    }
}
