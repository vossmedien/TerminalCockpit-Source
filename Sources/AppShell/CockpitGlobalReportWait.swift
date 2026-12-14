import CockpitInboxFeature
import Foundation
import OrchestrationFeature

/// What a pending report of a parent-less worker still waits for on its way into the coordinator's
/// chat: the stage and the kind of obstacle, never report text. Until TC#65 every obstacle logged
/// "durable chat not confirmed", once per minute for hours, and none could be told from another.
@MainActor
enum CockpitGlobalReportWait {
    enum Stage: String, Sendable {
        /// The durable note in the coordinator's chat.
        case chat
        /// The native takeover by the worker's project lead.
        case leadTakeover = "lead_takeover"
        case acknowledgement
    }

    /// Obstacles the delivery finds itself, before any call can throw.
    enum Held: String, Error, Sendable {
        case coordinatorNotConnected = "coordinator_not_connected"
        case storedReportDiffers = "stored_report_differs"
        case workerUnknown = "worker_unknown"
        case noReportHistory = "no_report_history"
    }

    private static var noted: [String: String] = [:]

    /// How long a report may wait for a binding or a lead takeover that may still come; after it a
    /// missing binding is final (a worker binds before it can report, ADR 0045).
    static let orphanGrace: TimeInterval = 60 * 60

    /// How long a lead takeover may fail before it counts as never coming. `invalid` and `conflict` also
    /// arise while tiles reattach or a lead switches accounts, so this is days, not the restart's minutes.
    static let leadTakeoverGrace: TimeInterval = 3 * 24 * 3600

    /// The lead's native takeover of an old report cannot happen anymore: no bound start, or a
    /// worker/lead binding that stayed missing for `leadTakeoverGrace`. Busy and every other error wait.
    static func leadTakeoverImpossible(_ error: any Error, report: DelegationReport, now: Date) -> Bool {
        guard now.timeIntervalSince(report.createdAt) >= leadTakeoverGrace else { return false }
        switch error {
        case LeadHandbackError.invalid, LeadHandbackError.conflict: return true
        default: return false
        }
    }

    static func reason(stage: Stage, error: Error) -> String {
        let kind: String = switch error {
        case let held as Held: held.rawValue
        // The coordinator's state is not loaded yet, or its store changed under the delivery.
        case OrchestrationError.stale: "coordinator_state_not_ready"
        case LeadHandbackError.busy: "lead_takeover_pending"
        case LeadHandbackError.conflict: "no_bound_start_or_changed_report"
        case LeadHandbackError.invalid: "worker_or_lead_binding_missing"
        case LeadHandbackError.nativeBoundary: "native_boundary"
        case PendingDelegationReport.Failure.changed: "report_changed"
        case is LeadHandbackOriginUnavailable: "worker_origin_unavailable"
        // Domain and code name any other error; its text never reaches the log.
        default: "\((error as NSError).domain) \((error as NSError).code)"
        }
        return "\(stage.rawValue): \(kind)"
    }

    /// Logs a wait once per report and reason; the next pass with the same reason stays silent.
    @discardableResult
    static func note(_ report: String, delegation: String, stage: Stage, error: Error) -> Bool {
        let reason = reason(stage: stage, error: error)
        guard noted.updateValue(reason, forKey: report) != reason else { return false }
        CockpitOrchestrationLog.logger.error(
            "Global worker report \(delegation, privacy: .public) retained: waits at \(reason, privacy: .public)",
        )
        return true
    }

    static func settle(_ report: String, delegation: String) {
        guard noted.removeValue(forKey: report) != nil else { return }
        CockpitOrchestrationLog.logger.notice(
            "Global worker report \(delegation, privacy: .public) delivered after its wait",
        )
    }

    /// The wait of a still pending report, for status lines.
    static func current(_ report: String) -> String? {
        noted[report]
    }
}
