import AutomationDomain
import CoreDomain
import Foundation
import PerformanceSupport

/// Heavy local builds of Cockpit workers while this Mac is saturated (TC#106). On 16.11.2026 an OpenCode
/// worker ran `next build` in a project copy (`.demo-run`) inside its worktree at load 252 while the shared
/// host rule sends such work to Inhouse. Once a minute the Cockpit reads the host's CPU ticks off the main
/// actor; only when the minute averaged 80 % or more does it list processes (`HeavyBuildProcessScan`) and
/// assign each to the worker whose folder holds its working directory. Each worker and kind of work is
/// reported once per load phase: an inbox entry, a line in the live feed and a note to the session. The
/// Cockpit never stops a process; `inhouse-run` and the guarded release script are not reported.
@MainActor
enum CockpitLoadWatch {
    static let interval: TimeInterval = 60
    nonisolated static let limit = 80.0
    /// A phase ends only below this, so a load hovering around 80 % stays one phase.
    static let release = 70.0
    static var lastRun = Date.distantPast
    static var previous: HostCPUTicks?
    static var inFlight = false
    static var phaseStart: Date?
    static var told = Set<String>()

    struct Finding: Equatable, Sendable {
        let session: SessionID
        let process: HeavyBuildProcess
        /// The hidden project copy inside the worker's folder the process runs in, e.g. `.demo-run`.
        let copy: String?
    }

    /// The phase after a reading: it starts at the limit and ends below `release`.
    static func phase(after load: Double, current: Date?, now: Date) -> Date? {
        if load >= limit {
            return current ?? now
        }
        return load < release ? nil : current
    }

    /// Findings not yet told in this phase, one per worker and kind; marks them as told.
    static func claim(_ findings: [Finding], told: inout Set<String>) -> [Finding] {
        findings.filter { told.insert(key($0)).inserted }
    }

    static func key(_ finding: Finding) -> String {
        finding.session.rawValue.uuidString + "|" + finding.process.kind
    }

    /// Off the main actor: the processes of a saturated host, assigned to the given worker folders.
    nonisolated static func findings(in folders: [(id: SessionID, path: String)]) -> [Finding] {
        HeavyBuildProcessScan.scan().compactMap { process in
            guard let session = HeavyBuildRules.owner(of: process.directory, among: folders),
                  let root = folders.first(where: { $0.id == session })?.path else { return nil }
            let copy = HeavyBuildRules.projectCopy(
                directory: process.directory, root: root, hasManifest: HeavyBuildProcessScan.hasManifest,
            )
            return Finding(session: session, process: process, copy: copy)
        }
    }

    static func text(_ finding: Finding, load: Double) -> String {
        let place = finding.copy.map {
            String(localized: " in der Projektkopie „\($0)“ im Worktree", bundle: .main)
        } ?? ""
        let percent = Int(load.rounded())
        return String(
            localized: """
            Hostregel: „\(finding.process.kind)“ (PID \(String(finding.process.pid))) läuft lokal\(place), \
            während dieser Mac zu \(percent) % belegt ist (Grenze 80 %). Schwere Builds und Tests über \
            `~/bin/inhouse-run -- <befehl>` starten; das Cockpit beendet nichts.
            """,
            bundle: .main,
        )
    }
}

extension CockpitRootView {
    /// Called from the delivery loop; runs at most once a minute and never measures on the main actor.
    func watchHostLoad(now: Date = Date()) {
        guard now.timeIntervalSince(CockpitLoadWatch.lastRun) >= CockpitLoadWatch.interval,
              !CockpitLoadWatch.inFlight else { return }
        CockpitLoadWatch.lastRun = now
        CockpitLoadWatch.inFlight = true
        let folders = workspaceSessions.filter { isWorkerTile($0.id) }.map { (id: $0.id, path: $0.path) }
        let previous = CockpitLoadWatch.previous
        Task {
            let (ticks, load, findings) = await Task.detached(priority: .utility) {
                let ticks = HostCPUTicks.current()
                let load = ticks.flatMap { current in previous.flatMap { current.busyPercent(since: $0) } }
                guard let load, load >= CockpitLoadWatch.limit, !folders.isEmpty else {
                    return (ticks, load, [CockpitLoadWatch.Finding]())
                }
                return (ticks, load, CockpitLoadWatch.findings(in: folders))
            }.value
            CockpitLoadWatch.inFlight = false
            CockpitLoadWatch.previous = ticks ?? previous
            guard let load else { return }
            CockpitLoadWatch.phaseStart = CockpitLoadWatch.phase(
                after: load, current: CockpitLoadWatch.phaseStart, now: now,
            )
            guard CockpitLoadWatch.phaseStart != nil else {
                CockpitLoadWatch.told.removeAll()
                return
            }
            for finding in CockpitLoadWatch.claim(findings, told: &CockpitLoadWatch.told) {
                reportHeavyBuild(finding, load: load, now: now)
            }
        }
    }

    private func reportHeavyBuild(_ finding: CockpitLoadWatch.Finding, load: Double, now: Date) {
        guard let session = windowRegistry.hotSession(for: finding.session) else { return }
        let text = CockpitLoadWatch.text(finding, load: load)
        let phase = Int(CockpitLoadWatch.phaseStart?.timeIntervalSince1970 ?? now.timeIntervalSince1970)
        CockpitFinishedWork.completions.append(InboxEvent(
            id: "host-load|" + CockpitLoadWatch.key(finding) + "|\(phase)",
            kind: .failure, status: .informational,
            title: String(localized: "Schwerer Build auf ausgelastetem Mac", bundle: .main),
            body: "\(session.project) · \(session.session)\n" + text,
            source: .init(
                label: session.session, projectID: session.projectID, sessionID: session.id,
                accountID: session.accountID, threadID: session.threadID,
            ),
            createdAt: now,
        ))
        CockpitWorkerLinks.shared.queue("[Cockpit] " + text, for: session.id, sender: .cockpit)
        let (kind, owner) = (finding.process.kind, session.id.rawValue.uuidString)
        CockpitOrchestrationLog.logger.notice(
            "host load \(Int(load), privacy: .public) %: \(kind, privacy: .public) of \(owner, privacy: .public)",
        )
        Task {
            await orchestration?.noteSessionEvent(
                text, sessionID: session.id, sessionTitle: "\(session.project) · \(session.session)",
                failed: false, event: true,
            )
        }
    }
}
