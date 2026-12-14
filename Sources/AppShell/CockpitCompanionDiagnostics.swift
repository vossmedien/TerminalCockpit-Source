import CodexAPI
import CompanionAPI
import CoreDomain
import CryptoKit
import Foundation
import SessionFeature

/// Read-only composition of existing observations. A catalog check cannot prove a native backend repair.
enum CockpitCompanionDiagnostics {
    static let catalogRepairCapability = "refreshSessionCatalog/v1"

    static func snapshots(
        binding: CompanionSessionBinding, native: CodexNativeWorkSnapshot,
        catalog: ProjectSessionCatalogSnapshot?, doctor: CodexDoctorReport?,
        receipts: [NativeInstructionReceipt], now: Date,
    ) -> [CompanionDiagnosticSnapshot] {
        guard binding.isCurrent(now: now), native.isFresh(now: now), native.matches(
            accountID: AccountID(rawValue: binding.accountID),
            historyAccountID: AccountID(rawValue: binding.historyAccountID),
            threadID: binding.threadID, runtimeIdentifier: binding.backendGeneration,
        ) else { return [] }
        var result = nativeFindings(native, binding: binding)
        if let catalog, validDate(catalog.loadedAt, now: now) {
            result += catalogFindings(catalog, binding: binding)
        }
        if let doctor, validDate(doctor.fetchedAt, now: now) {
            result += doctor.checks.filter { $0.status != .ok }.map {
                finding(
                    "doctor:" + $0.id, binding: binding, source: "Codex doctor · Accountprofil",
                    observedAt: doctor.fetchedAt, text: $0.summary,
                    next: $0.remediation ?? "Systemcheck am Mac prüfen; keine automatische Reparatur.",
                )
            }
        }
        result += receipts.filter { receiptMatches($0, binding: binding) && validDate($0.updatedAt, now: now) }.map {
            finding(
                "instruction:" + $0.intentID, binding: binding, source: "NativeInstructionJournal",
                observedAt: $0.updatedAt, text: "Die native Annahme dieses Auftrags ist ungeklärt.",
                next: "Originalauftrag am Mac abgleichen; keinen zweiten Auftrag senden.",
            )
        }
        return Array(result.prefix(12))
    }

    private static func nativeFindings(
        _ native: CodexNativeWorkSnapshot, binding: CompanionSessionBinding,
    ) -> [CompanionDiagnosticSnapshot] {
        let background = native.backgroundWork
        let fullBackground = background.map {
            !$0.isStale && !$0.hasMore && $0.capturedAt >= native.readStartedAt && $0.capturedAt <= native.capturedAt
        } ?? false
        guard !fullBackground || native.subagents == nil || native.subagents?.hasMore == true
            || native.isWorking == nil || !native.goalWasRead else { return [] }
        let unknown = finding(
            "native-work-coverage", binding: binding, source: native.source, observedAt: native.capturedAt,
            text: "Turn-, Child-, Hintergrund- oder Goalbeobachtung ist unvollständig; Arbeitsende bleibt unbekannt.",
            next: "Originale Session am Mac prüfen; laufende oder unbekannte Arbeit offen lassen.",
        )
        return [unknown]
    }

    private static func catalogFindings(
        _ catalog: ProjectSessionCatalogSnapshot, binding: CompanionSessionBinding,
    ) -> [CompanionDiagnosticSnapshot] {
        catalog.failures.filter { $0.account.id.rawValue == binding.accountID }.map { failure in
            var result = finding(
                "catalog", binding: binding,
                source: catalog
                    .usedCachedData ? "SessionCatalog · vorhandener Accountkatalog" : "SessionCatalog · Accountread",
                observedAt: catalog.loadedAt, text: failure.message,
                next: "Sessionkatalog dieses Accounts erneut lesen; native Verbindung separat prüfen.",
            )
            result.repairCapability = catalogRepairCapability
            return result
        }
    }

    static func receiptMatches(_ receipt: NativeInstructionReceipt, binding: CompanionSessionBinding) -> Bool {
        [.submitted, .unknown].contains(receipt.phase)
            && receipt.target.engineIdentifier == "codex"
            && receipt.target.sessionID.rawValue == binding.sessionID
            && receipt.target.projectID.rawValue == binding.projectID
            && receipt.target.accountID.rawValue == binding.accountID
            && (receipt.target.threadID ?? receipt.observedThreadID) == binding.threadID
            && receipt.target.runtimeRevision == binding.frontendGeneration
            && receipt.updatedAt.timeIntervalSince1970.isFinite
    }

    static func finding(
        _ kind: String, binding: CompanionSessionBinding, source: String, observedAt: Date,
        text: String, next: String,
    ) -> CompanionDiagnosticSnapshot {
        let fields = [kind, binding.revision, String(observedAt.timeIntervalSince1970), text]
        let id = SHA256.hash(data: Data(fields.joined(separator: "\u{0}").utf8))
            .map { String(format: "%02x", $0) }.joined()
        return .init(id: id, source: source, observedAt: observedAt, target: binding, finding: text, nextAction: next)
    }

    private static func validDate(_ date: Date, now: Date) -> Bool {
        date.timeIntervalSince1970.isFinite && date <= now
    }
}
