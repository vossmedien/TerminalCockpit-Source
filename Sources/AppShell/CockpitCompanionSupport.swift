import AppKit
import CockpitInboxFeature
import CompanionAPI
import CompanionFeature
import Foundation

@MainActor
enum CompanionImageCleanup {
    private static var lastRun = Date.distantPast

    static func runHourly(now: Date = Date()) {
        guard now.timeIntervalSince(lastRun) >= 3600 else { return }
        lastRun = now
        Task.detached(priority: .utility) { CompanionImageInbox.standard.removeExpired() }
    }
}

/// `Host.current()` may resolve names and block; the companion asks for it every few seconds.
enum CompanionMacName {
    static let value = Host.current().localizedName ?? "Mac"
}

extension CockpitRootView {
    /// A sleeping or waiting session shows its resource state instead of its last activity.
    static func applyResourceState(
        _ resource: CockpitResourceState?,
        to snapshot: inout CompanionSessionSnapshot,
    ) {
        guard let resource else { return }
        snapshot.state = resource.kind == .sleeping ? "stopped" : "checking"
        let time = resource.since.map { " · " + $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
        snapshot.observation = .init(state: .partial, detail: resource.title + " · " + resource.detail + time)
    }
}
