import CockpitInboxFeature
import CoreDomain
import Foundation
import SessionFeature
import TerminalHostRuntimeAdapter

struct CockpitResourceState: Equatable {
    enum Kind: Equatable, Sendable { case sleeping, waiting, transitioning, unknown }
    let kind: Kind
    let title: String
    let detail: String
    let since: Date?
    var symbol: String {
        switch kind {
        case .sleeping: "moon.zzz"
        case .waiting: "hourglass"
        case .transitioning: "arrow.triangle.2.circlepath"
        case .unknown: "questionmark.circle"
        }
    }
}

extension CockpitRootView {
    func resourceStatusExplanation(_ session: WorkspaceSession, stopped: Bool) -> [String] {
        var lines: [String] = []
        if let resource = CockpitResourceComposition.shared.state(for: session.id) {
            lines.append(resource.title + " · " + resource.detail)
            if let since = resource.since {
                lines.append(since.formatted(date: .abbreviated, time: .standard))
            }
        }
        if stopped {
            lines.append(String(
                localized: "Startsperre bleibt bis zum ausdrücklichen Fortsetzen aktiv.",
                bundle: .main,
            ))
        }
        return lines
    }
}

extension CockpitResourceComposition {
    func state(for id: SessionID) -> CockpitResourceState? {
        if unreadableSleepIDs.contains(id) {
            return .init(
                kind: .unknown,
                title: String(localized: "Schlafzustand ungeklärt", bundle: .main),
                detail: String(
                    localized: "Originalzustand prüfen. Keine automatische Wiederaufnahme.",
                    bundle: .main,
                ),
                since: nil,
            )
        }
        if let sleep = sleeps[id], sleep.blocksPassiveRestore {
            let title: String
            let kind: CockpitResourceState.Kind
            // A stranded sleep's CLI has ended and its next input wakes it like any sleep.
            switch sleep.isStranded ? .sleeping : sleep.phase {
            case .sleeping: title = String(localized: "Schläft", bundle: .main); kind = .sleeping
            case .preparing: title = String(localized: "Schlaf wird geprüft", bundle: .main); kind = .transitioning
            case .resuming: title = String(localized: "Wiederaufnahme wartet", bundle: .main); kind = .transitioning
            case .unknown, .awake: title = String(localized: "Schlafzustand ungeklärt", bundle: .main); kind = .unknown
            }
            let reason = Self.sleepReason(sleep.reason)
            let detail = sleep.backend == .retainedShared
                ? reason + " · " + String(
                    localized: "Gemeinsames Backend bleibt für andere Arbeit aktiv.",
                    bundle: .main,
                ) : reason
            return .init(kind: kind, title: title, detail: detail, since: sleep.updatedAt)
        }
        return starts.values.filter { $0.sessionID == id && $0.isPending }
            .sorted { $0.request.createdAt < $1.request.createdAt }.first.map(state(for:))
    }

    /// The unknown state comes from an unsettled start original, not from a sleep record.
    func isStartUnknown(_ id: SessionID) -> Bool {
        !unreadableSleepIDs.contains(id) && sleeps[id]?.blocksPassiveRestore != true
            && state(for: id)?.kind == .unknown
    }

    func state(for start: CockpitResourceStartRecord) -> CockpitResourceState {
        .init(
            kind: start.uncertain ? .unknown : .waiting,
            title: start.uncertain ? String(localized: "Startausgang ungeklärt", bundle: .main)
                : String(localized: "Wartet auf Ressourcen", bundle: .main),
            detail: Self.startReason(start.reservation?.ticket.reason), since: start.request.createdAt,
        )
    }

    static func sleepReason(_ reason: SessionSleepReason) -> String {
        switch reason {
        case .inactivity: String(localized: "Ruhezeit ohne Nutzung abgelaufen", bundle: .main)
        case .memoryPressure: String(localized: "Speicherdruck", bundle: .main)
        case .manual: String(localized: "Manuell schlafen gelegt", bundle: .main)
        }
    }

    private static func startReason(_ reason: String?) -> String {
        switch reason {
        case "critical memory pressure": String(localized: "Kritischer Speicherdruck", bundle: .main)
        case "automatic starts paused during memory warning": String(
                localized: "Automatischer Start bei Speicherwarnung zurückgestellt",
                bundle: .main,
            )
        case "concurrent startup limit": String(localized: "Andere Starts belegen die Startplätze", bundle: .main)
        case "insufficient memory headroom": String(localized: "Speicherreserve bleibt geschützt", bundle: .main)
        case "host pressure unknown or stale", "available memory unknown": String(
                localized: "Ressourcenzustand unbekannt oder veraltet",
                bundle: .main,
            )
        default: String(localized: "Originalzustand prüfen. Keine automatische Wiederaufnahme.", bundle: .main)
        }
    }

    func reconcileStart(_ key: String) async {
        guard startOwners[key] != nil else {
            // No caller owns it any more: settle it by the shared resolution table.
            return await settleStaleStart(key, evidence: .unknown)
        }
        guard let record = starts[key], let reservation = record.reservation else { return }
        do {
            let current = try await Task
                .detached(priority: .utility) { try HostStartAdmissionClient().status(reservation) }.value
            try updateStart(current, uncertain: record.uncertain && current.ticket.state != .cancelled)
        } catch {
            try? updateStart(reservation, uncertain: true)
        }
    }
}

extension CockpitRootView {
    func projectLeadActivity(_ activity: SidebarSessionActivity) -> String {
        switch activity {
        case .working: "Nativer Turn aktiv"
        case .background: "Native Hintergrundarbeit aktiv"
        case .waiting: "Wartet auf eine Eingabe oder Freigabe"
        case .blocked: "Nativer Wartegrund · Session öffnen"
        case .stopped: "Nicht verbunden · Nachrichten bleiben bis zur Originalfortsetzung vorgemerkt"
        case .sleeping: "Schläft · gezielt fortsetzen"
        case .resourceWaiting: "Wartet auf Ressourcen · ursprünglicher Auftrag bleibt erhalten"
        case .resourceUnknown: "Ressourcenzustand ungeklärt · Originalzustand prüfen"
        case .idle: "Kein aktiver Turn belegt · direkte Nachricht möglich"
        }
    }
}

extension CockpitResourceState {
    static func resourceNextStep(_ status: SessionStatus) -> String {
        if case .scopeStopped = status {
            return String(localized: "Nächster Schritt: Bereich ausdrücklich fortsetzen.", bundle: .main)
        }
        return String(localized: "Nächster Schritt: Ressourcen öffnen und nur diese Session bedienen.", bundle: .main)
    }

    static func connectionNextStep(_ status: SessionStatus) -> String {
        if status == .unavailable {
            return String(
                localized: "Nächster Schritt: Die Verbindung zum laufenden Codex-Prozess prüfen.",
                bundle: .main,
            )
        }
        return String(
            localized: "Nächster Schritt: Kurz warten, die Hintergrundarbeit wird noch ermittelt.",
            bundle: .main,
        )
    }
}
