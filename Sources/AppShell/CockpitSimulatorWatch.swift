import CodexRuntime
import CoreDomain
import Foundation

/// A worker that boots a simulator shuts it down when it finishes (worker role). A booted simulator
/// whose owner ended keeps hundreds of processes alive (16.11.2026: "Pling Live Timeline 96373" with its
/// creator gone, two simulators over 320 processes). Who booted it is not provable, and the user may
/// use one by hand, so the Cockpit only reports: once per booted set, while no session works.
struct CockpitBootedSimulator: Equatable, Sendable {
    let udid: String
    let name: String
    let lastBootedAt: Date?
}

enum CockpitSimulatorWatch {
    /// A simulator booted less than this ago may still be starting a worker's test.
    static let minimumAge: TimeInterval = 30 * 60
    @MainActor static var reported: Set<String> = []

    /// `xcrun simctl list devices booted -j`; nil for unreadable output.
    static func parse(_ data: Data) -> [CockpitBootedSimulator]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let runtimes = root["devices"] as? [String: [[String: Any]]] else { return nil }
        let formatter = ISO8601DateFormatter()
        return runtimes.values.flatMap(\.self).compactMap { device in
            guard device["state"] as? String == "Booted", let udid = device["udid"] as? String else { return nil }
            return .init(
                udid: udid, name: device["name"] as? String ?? udid,
                lastBootedAt: (device["lastBootedAt"] as? String).flatMap(formatter.date(from:)),
            )
        }.sorted { $0.udid < $1.udid }
    }

    /// The simulators to report: booted long enough, while no session works; nil when the set is unchanged.
    static func toReport(
        _ booted: [CockpitBootedSimulator], anySessionWorks: Bool, reported: Set<String>, now: Date,
    ) -> [CockpitBootedSimulator]? {
        guard !anySessionWorks else { return nil }
        let idle = booted.filter { now.timeIntervalSince($0.lastBootedAt ?? .distantPast) >= minimumAge }
        guard !idle.isEmpty, Set(idle.map(\.udid)) != reported else { return nil }
        return idle
    }

    /// Bounded read of the booted devices through the shared detached runner (no `Process` in
    /// AppShell); never boots or shuts anything down. A failure or timeout reads as unknown (nil).
    static func readBooted(timeout: Duration = .seconds(10)) async -> [CockpitBootedSimulator]? {
        guard let output = try? await CodexProcessExecutor().run(
            executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: ["simctl", "list", "devices", "booted", "-j"], timeout: timeout,
        ), output.status == 0 else { return nil }
        return parse(output.stdout)
    }
}

extension CockpitRootView {
    func reportIdleSimulators(now: Date = Date()) async {
        guard let booted = await CockpitSimulatorWatch.readBooted() else { return }
        if booted.isEmpty {
            CockpitSimulatorWatch.reported = []
            return
        }
        // Only a running tile that works in the foreground or with subagents may use the simulator; a
        // closed tile or a lead waiting for a worker (`.background`) does not.
        let works = workspaceSessions.contains { session in
            guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true else { return false }
            switch sessionStatus(for: session) {
            case .working, .subagents: return true
            default: return false
            }
        }
        guard let idle = CockpitSimulatorWatch.toReport(
            booted, anySessionWorks: works, reported: CockpitSimulatorWatch.reported, now: now,
        ) else { return }
        CockpitSimulatorWatch.reported = Set(idle.map(\.udid))
        let names = idle.map(\.name).joined(separator: ", ")
        CockpitOrchestrationLog.logger.notice(
            "booted simulators without working session: \(idle.count, privacy: .public)",
        )
        projectNotice = ProjectNotice(
            title: String(localized: "Simulator läuft ohne arbeitende Session", bundle: .main),
            message: String(
                localized: "\(names) ist gebootet, keine Session arbeitet. Nicht benötigt? Herunterfahren spart Last.",
                bundle: .main,
            ),
        )
    }
}
