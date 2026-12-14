import CoreDomain
import DesignSystem
import Foundation
import Observation
import RemoteSessionHostAdapter
import SwiftUI

/// Where each worker runs and how busy each Mac is (delegation 8a026ada): one reading every 30 s while
/// a chip is shown, measured off the main actor (`RemoteHostLoadMonitor`, `LocalHostLoad`), and the
/// site of every recorded tile (`RemoteSessionRegistry`). A tile without a record runs on this Mac.
@MainActor
@Observable
final class CockpitHostLoads {
    static let shared = CockpitHostLoads()

    private(set) var local: Double?
    private(set) var readings: [RemoteHostLoadMonitor.Reading] = []
    private(set) var sites: [UUID: String] = [:]
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var lastRequest = Date.distantPast

    func refreshIfDue(now: Date = Date()) {
        guard !refreshing, now.timeIntervalSince(lastRequest) >= 30 else { return }
        refreshing = true
        lastRequest = now
        let enabled = RemoteSessionService.all.filter { service in
            service.site.name == RemoteHostSite.light-host().name
                ? CockpitRemoteWorkers.isMac99Enabled : CockpitRemoteWorkers.isEnabled
        }.map(\.site)
        Task {
            let (local, readings, sites) = await Task.detached(priority: .utility) {
                let readings = RemoteHostLoadMonitor.shared.readings(for: enabled, maxAge: 60)
                let sites = Dictionary(
                    RemoteSessionRegistry.standard.all().map { ($0.tileID, $0.site) }, uniquingKeysWith: { $1 },
                )
                return (LocalHostLoad.shared.busy(), readings, sites)
            }.value
            self.local = local
            self.readings = readings
            self.sites = sites
            refreshing = false
        }
    }

    func site(of tile: SessionID) -> String {
        sites[tile.rawValue] ?? RemoteSiteRanking.localName
    }

    func busy(_ site: String) -> Double? {
        site == RemoteSiteRanking.localName ? local : readings.first { $0.site == site }?.cpuBusy
    }

    /// One line per Mac for the chip's help: load and, for a site, its sessions.
    var summary: [String] {
        [RemoteSiteRanking.localName + ": " + Self.percent(local)] + readings.map { reading in
            let sessions = String(
                localized: "\(reading.sessionCount)/\(reading.maximumSessions) Sitzungen", bundle: .main,
            )
            let state = reading.cpuBusy == nil
                ? String(localized: "nicht erreichbar", bundle: .main)
                : Self.percent(reading.cpuBusy) + " · " + sessions
            return reading.site + ": " + state
        }
    }

    static func percent(_ value: Double?) -> String {
        value.map { "\(Int(($0 * 100).rounded())) %" } ?? "–"
    }
}

/// The host chip in a worker tile's header (Signal colors): secondary for this Mac, info for another
/// one, its load in the working color from the 80 % target on. The help lists every Mac's load.
struct SessionHostBadge: View {
    let sessionID: SessionID
    private var loads = CockpitHostLoads.shared

    init(sessionID: SessionID) {
        self.sessionID = sessionID
    }

    /// A worker of a lead or of an external delegation (TC#125); leads and plain sessions show no chip.
    private var isWorker: Bool {
        let links = CockpitWorkerLinks.shared
        return links.links[sessionID] != nil || links.externalLinks[sessionID] != nil
    }

    var body: some View {
        let site = loads.site(of: sessionID)
        if isWorker || site != RemoteSiteRanking.localName {
            let remote = site != RemoteSiteRanking.localName
            let busy = loads.busy(site)
            HStack(spacing: CockpitSpacing.xSmall) {
                Image(systemName: remote ? "arrow.left.arrow.right" : "desktopcomputer").imageScale(.small)
                Text(verbatim: site)
                Text(verbatim: CockpitHostLoads.percent(busy))
                    .foregroundStyle(
                        (busy ?? 0) >= RemoteSiteRanking.target ? CockpitSignal.workingText : CockpitSignal.secondary,
                    )
            }
            .lineLimit(1)
            .font(.caption.weight(.medium))
            .foregroundStyle(remote ? CockpitSignal.info : CockpitSignal.secondary)
            .padding(.horizontal, CockpitSpacing.small)
            .padding(.vertical, 2)
            .background(Capsule().fill(CockpitSignal.surfaceRaised))
            .help(
                String(localized: "Läuft auf \(site)", bundle: .main) + "\n" + loads.summary.joined(separator: "\n"),
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel(String(localized: "Läuft auf \(site)", bundle: .main))
            .task {
                // Abfrageschleife: Takt 30 s, solange der Chip sichtbar ist; refreshIfDue liest höchstens alle 30 s
                // für alle Chips gemeinsam (Lesung abseits des Main Actors); Grenze ist der Abbruch der Task.
                while !Task.isCancelled {
                    loads.refreshIfDue()
                    try? await Task.sleep(for: .seconds(30))
                }
            }
        }
    }
}
