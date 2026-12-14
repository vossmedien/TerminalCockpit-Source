import AutomationDomain
import CryptoKit
import Foundation

/// A worker report that waits for something only a person changes gets one Inbox entry with its reason and
/// what to do, instead of waiting silently behind a log line (TC#148, after the restart of build 2015:
/// 91ebfc85 "Lead im Bereichsstopp", 040d4c98/b8b7d7f5 "addressed elsewhere than its captured parent",
/// ed282de9 "acknowledgement failed"). Once per report and reason, across restarts (`key`); a reason that
/// passes by itself (a tile loading, a lead waking) stays a log line.
@MainActor
enum CockpitInboxStuckReports {
    static let key = "cockpit.worker-report.stuck-notices"
    /// Markers older than this are dropped, so the list stays small.
    static let keep: TimeInterval = 30 * 24 * 60 * 60
    /// Tests swap in their own suite.
    static var defaults: UserDefaults = .cockpit
    static let addressedElsewhere = "waits: addressed elsewhere than its captured parent"
    static let acknowledgementFailed = "Bericht zugestellt, Abhaken der Berichtsdatei fehlgeschlagen"

    /// What to do about a reason only a person ends; nil for one that passes by itself. A held lead account says
    /// so once per episode in `CockpitLeadAccountNotice`, and an unverified one passes by itself after a start.
    static func action(for reason: String) -> String? {
        typealias Hold = CockpitWorkerReportWaits.ClosedLeadHold
        return switch reason {
        case Hold.globalStop.rawValue: "Globalen Stopp aufheben; danach erhält der Lead den Bericht."
        case Hold.stopped.rawValue:
            "Bereichsstopp des Projekts freigeben (am Mac oder mit cockpit_project_stop_release); danach "
                + "startet der Lead und erhält den Bericht."
        case Hold.paused.rawValue: "Pause des Leads aufheben; danach erhält er den Bericht."
        case Hold.restorationFailed.rawValue: "Lead-Kachel öffnen und neu starten; danach erhält sie den Bericht."
        case addressedElsewhere:
            "Die Lead-Kachel führt inzwischen eine andere Konversation als beim Bericht; dort wird er nie "
                + "eingegeben. Lead-Kachel öffnen und den Bericht übernehmen, oder die Delegation mit "
                + "cockpit_tasks close_stalled schließen."
        case acknowledgementFailed:
            "Der Bericht wurde verarbeitet; nur seine Datei unter Delegations/ ließ sich nicht abhaken. "
                + "Schreibrechte des Ordners prüfen; der Bericht wird nicht doppelt zugestellt."
        default: nil
        }
    }

    /// Posts the entry the first time this report waits for this reason; false otherwise. The ledger keeps
    /// one stamp per report and reason: positive while it hangs, negative once resolved, so a reason is said
    /// once even across restarts and its entry can still be resolved after one.
    @discardableResult
    static func notice(report: String, reason: String, source: InboxSource?, now: Date = Date()) -> Bool {
        guard let action = action(for: reason) else { return false }
        let marker = report + "|" + reason, stamp = now.timeIntervalSince1970
        var said = ledger(now: now)
        guard said[marker] == nil else { return false }
        said[marker] = stamp
        defaults.set(said, forKey: key)
        CockpitFinishedWork.completions.append(InboxEvent(
            id: eventID(report: report, reason: reason), kind: .failure, status: .failed,
            title: "Worker-Bericht hängt · " + (source?.label ?? report),
            body: "Grund: " + reason + "\n\nHandlungsweg: " + action + "\n\nBericht: " + report,
            source: source ?? InboxSource(label: report), createdAt: now,
        ))
        CockpitOrchestrationLog.logger.notice("worker report \(report, privacy: .public) stuck: inbox notice")
        return true
    }

    /// A failed acknowledgement leaves the file for the next pass (`acknowledgeOrLog`): logged, said once.
    static func logAcknowledgementFailure(_ report: String) {
        CockpitOrchestrationLog.logger.error(
            "worker report \(report, privacy: .public) stays pending: acknowledgement failed",
        )
        notice(report: report, reason: acknowledgementFailed, source: nil)
    }

    /// The delegation's report moved on (`CockpitWorkerReportWaits.settle`): its entries say so, also those of
    /// an earlier run (the same event ID replaces the stored entry). A failed acknowledgement stays open: the
    /// file is still there, and `settle` follows every acknowledgement attempt.
    static func resolve(_ delegationID: String, now: Date = Date()) {
        var said = ledger(now: now)
        let open = said.filter { marker, stamp in
            stamp > 0 && marker.contains("report-" + delegationID + "-")
                && !marker.hasSuffix("|" + acknowledgementFailed)
        }
        guard !open.isEmpty else { return }
        for (marker, stamp) in open {
            said[marker] = -stamp
            guard let split = marker.firstIndex(of: "|") else { continue }
            let report = String(marker[..<split]), reason = String(marker[marker.index(after: split)...])
            let id = eventID(report: report, reason: reason)
            var settled = CockpitFinishedWork.completions.last { $0.id == id } ?? InboxEvent(
                id: id, kind: .failure, status: .failed, title: "Worker-Bericht hängt · " + report,
                body: "Grund: " + reason + "\n\nBericht: " + report, source: InboxSource(label: report),
                createdAt: Date(timeIntervalSince1970: stamp),
            )
            settled.status = .resolved
            settled.updatedAt = now
            CockpitFinishedWork.completions.removeAll { $0.id == id }
            CockpitFinishedWork.completions.append(settled)
        }
        defaults.set(said, forKey: key)
    }

    private static func ledger(now: Date) -> [String: Double] {
        let stamp = now.timeIntervalSince1970
        return (defaults.dictionary(forKey: key) as? [String: Double] ?? [:]).filter { stamp - abs($0.value) < keep }
    }

    private static func eventID(report: String, reason: String) -> String {
        "worker-report-stuck|" + report + "|" + digest(reason)
    }

    private static func digest(_ reason: String) -> String {
        SHA256.hash(data: Data(reason.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }
}
