import CodexAPI
import CompanionAPI
import CoreDomain
import Diagnostics
import Foundation

extension CockpitRootView {
    /// One batch from the existing cache and journal; publishing performs no additional native read.
    func companionProjectDiagnostics(now: Date) -> [UUID: [CompanionDiagnosticSnapshot]] {
        let receipts = Dictionary(
            grouping: NativeInstructionJournal.shared.records.values.map(\.receipt),
            by: { $0.target.sessionID },
        )
        let redactor = SensitiveValueRedactor()
        let repairs = Dictionary(grouping: CockpitCompanion.shared.bridge.diagnosticRepairSnapshots(now: now)) {
            $0.target.sessionID
        }
        // Only a taken measurement uses the bindings; building them walks every runtime.
        let resources = resourceController?.measurement == nil ? [:] : Dictionary(
            resourceSessionBindings.map { ($0.sessionID, $0) },
            uniquingKeysWith: { first, _ in first },
        )
        var result: [UUID: [CompanionDiagnosticSnapshot]] = [:]
        for session in workspaceSessions {
            guard let observation = companionPublishedObservation(for: session, now: now) else { continue }
            var findings = CockpitCompanionDiagnostics.snapshots(
                binding: observation.binding, native: observation.nativeWork,
                catalog: sessionCatalogController.diagnosticSnapshot(for: session.path),
                doctor: companionAccountDoctorReport(for: session.accountID),
                receipts: receipts[session.id] ?? [], now: now,
            )
            if let measurement = resourceController?.measurement, let current = resources[session.id],
               let resource = CockpitCompanionResourceDiagnostics.snapshot(
                   observation: measurement.observation, inventory: measurement.inventory,
                   current: current, binding: observation.binding, now: now,
               ) {
                findings.append(resource)
            }
            findings = CockpitCompanionDiagnostics.mergingRepairs(
                repairs[session.id.rawValue] ?? [], into: findings, current: observation.binding, now: now,
            )
            result[session.projectID.rawValue, default: []] += findings.map {
                redactedCompanionDiagnostic($0, using: redactor)
            }
        }
        return result.mapValues { Array($0.prefix(24)) }
    }

    private func redactedCompanionDiagnostic(
        _ diagnostic: CompanionDiagnosticSnapshot, using redactor: SensitiveValueRedactor,
    ) -> CompanionDiagnosticSnapshot {
        var safe = CompanionDiagnosticSnapshot(
            id: diagnostic.id, source: diagnostic.source, observedAt: diagnostic.observedAt,
            target: diagnostic.target, finding: redactor.redactSecrets(diagnostic.finding),
            nextAction: redactor.redactSecrets(diagnostic.nextAction),
        )
        safe.repairCapability = diagnostic.repairCapability
        safe.repairRequestID = diagnostic.repairRequestID
        safe.rereadAt = diagnostic.rereadAt
        safe.rereadResult = diagnostic.rereadResult.map { redactor.redactSecrets($0) }
        return safe
    }

    private func companionAccountDoctorReport(for account: AccountID) -> CodexDoctorReport? {
        guard let check = accountController.activeSystemCheck, check.accountID == account,
              case let .ready(report) = check.state else { return nil }
        return report
    }
}
