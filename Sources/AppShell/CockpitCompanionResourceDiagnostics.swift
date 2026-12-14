import CompanionAPI
import Foundation
import PerformanceSupport

enum CockpitCompanionResourceDiagnostics {
    /// The existing sample's frontend process only; neither native work nor backend health is inferred.
    static func snapshot(
        observation: ProcessResourceObservation, inventory: ProcessResourceInventory,
        current: CockpitResourceSessionBinding, binding: CompanionSessionBinding, now: Date,
    ) -> CompanionDiagnosticSnapshot? {
        guard binding.isCurrent(now: now), current.sessionID.rawValue == binding.sessionID,
              current.projectID.rawValue == binding.projectID, current.accountID.rawValue == binding.accountID,
              current.threadID == binding.threadID, let identity = current.identity,
              current.processIdentifier == identity.processIdentifier,
              inventory.capturedAt.timeIntervalSince1970.isFinite, inventory.capturedAt <= now,
              let owner = inventory.owners.first(where: { $0.id == current.owner.id }), owner == current.owner,
              observation.bindings.contains(where: {
                  $0.id == "terminal:" + owner.id && $0.revision == current.revision
                      && $0.processIdentifier == identity.processIdentifier
                      && $0.expectedStart == .init(seconds: identity.seconds, microseconds: identity.microseconds)
                      && $0.ownerIDs == [owner.id]
              }) else { return nil }
        let process = inventory.processes.first { $0.processIdentifier == identity.processIdentifier }
        let metrics = process.flatMap { usage in
            usage.ownerIDs == [owner.id]
                && usage.startIdentity == .init(seconds: identity.seconds, microseconds: identity.microseconds)
                && !inventory.issues.contains(where: { $0.processIdentifier == identity.processIdentifier })
                ? usage.metrics : nil
        }
        let fresh = now.timeIntervalSince(inventory.capturedAt) <= 60
        let text: String = if fresh, let metrics, metrics.cpuPercent.isFinite, metrics.cpuPercent >= 0,
                              metrics.rssKilobytes >= 0 {
            "Frontendprozess: CPU \(metrics.cpuPercent.formatted()) % (macOS Prozessmittel), "
                + "RSS \(metrics.rssKilobytes) KiB. Teilbeobachtung; native Arbeit und Backends separat prüfen."
        } else {
            fresh ? "Die vorhandene Ressourcenmessung belegt den Originalfrontendprozess nicht vollständig."
                : "Die vorhandene Ressourcenmessung des Originalfrontendprozesses ist veraltet."
        }
        return CockpitCompanionDiagnostics.finding(
            "frontend-resources", binding: binding, source: "ProcessResourceMeasurement · Originalfrontend",
            observedAt: inventory.capturedAt, text: text, next: "Vorhandene Ressourcenmessung am Mac erneuern.",
        )
    }
}
