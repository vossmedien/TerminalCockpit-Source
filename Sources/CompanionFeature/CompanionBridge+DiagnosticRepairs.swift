import CompanionAPI
import Foundation

public extension CompanionBridge {
    /// Historical presentation only. The original ledger remains the sole command owner.
    func diagnosticRepairSnapshots(now: Date = Date()) -> [CompanionDiagnosticSnapshot] {
        var seen = Set<String>()
        return ledger.repairEntries(now: now).compactMap { entry in
            guard let snapshot = Self.diagnosticRepairSnapshot(entry, now: now),
                  seen.insert(snapshot.target.sessionID.uuidString + "/" + snapshot.target.revision + "/" + snapshot.id)
                  .inserted else { return nil }
            return snapshot
        }
    }
}

extension CompanionBridge {
    static func diagnosticRepairSnapshot(
        _ entry: CompanionCommandLedger.Entry, now: Date,
    ) -> CompanionDiagnosticSnapshot? {
        let command = entry.command
        guard command.action == .repairSession, entry.authentication != nil,
              let request = command.repairRequest, let binding = command.targetBinding, binding.isValid,
              request.diagnosticObservedAt.timeIntervalSince1970.isFinite,
              request.diagnosticObservedAt <= entry.recordedAt else { return nil }
        var snapshot = CompanionDiagnosticSnapshot(
            id: request.diagnosticID, source: "CompanionCommandLedger · Originalauftrag",
            observedAt: request.diagnosticObservedAt, target: binding,
            finding: "Der Originalauftrag ist erfasst; sein Nachread ist noch nicht bestätigt.",
            nextAction: "Originalauftrag am Mac prüfen; keine automatische Wiederholung.",
        )
        snapshot.repairRequestID = command.commandID
        guard let result = entry.result else { return snapshot }
        guard result.matches(command), result.handledAt.timeIntervalSince1970.isFinite,
              result.handledAt >= entry.recordedAt, result.handledAt <= now else { return nil }
        guard let receipt = result.receipt else { return snapshot }
        return completedRepair(
            snapshot,
            command: command,
            result: result,
            receipt: receipt,
            recordedAt: entry.recordedAt,
        )
    }

    private static func completedRepair(
        _ pending: CompanionDiagnosticSnapshot, command: CompanionCommand,
        result: CompanionCommandResult, receipt: CompanionCommandReceipt, recordedAt: Date,
    ) -> CompanionDiagnosticSnapshot? {
        guard receipt.matches(command), receipt.intentID == command.commandID.uuidString,
              receipt.updatedAt.timeIntervalSince1970.isFinite,
              receipt.updatedAt >= recordedAt, receipt.updatedAt <= result.handledAt,
              let source = receipt.source, !source.isEmpty else { return nil }
        let verified = receipt.phase == "verified" && result.outcome == .executed && result.reason == nil
        let readTime = receipt.resultObservedAt.flatMap { date in
            date.timeIntervalSince1970.isFinite && date >= recordedAt && date <= receipt.updatedAt ? date : nil
        }
        guard !verified || readTime != nil else { return nil }
        var snapshot = CompanionDiagnosticSnapshot(
            id: pending.id, source: source, observedAt: pending.observedAt, target: pending.target,
            finding: verified ? "Der gebundene Nachread dieses Diagnosefalls ist bestätigt."
                : "Der Nachread dieses Originalauftrags bleibt ungeklärt.",
            nextAction: receipt.nextAction ?? "Originalauftrag am Mac prüfen; keine automatische Wiederholung.",
        )
        snapshot.repairRequestID = command.commandID
        snapshot.rereadAt = verified ? readTime : nil
        snapshot.rereadResult = verified ? result.detail ?? receipt.nextAction : nil
        // No repair capability: a historical result never authorizes another effect.
        return snapshot
    }
}
