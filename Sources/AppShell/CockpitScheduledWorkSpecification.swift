import AutomationDomain
import CoreDomain
import CryptoKit
import Foundation

/// Stable recovery metadata for the existing worker and native-instruction paths, not a second queue.
enum CockpitScheduledWorkSpecification {
    static func delegationID(for run: ScheduledRun) -> String {
        "schedule-" + SHA256.hash(data: Data(run.id.utf8)).prefix(8)
            .map { String(format: "%02x", $0) }.joined()
    }

    static func draft(for run: ScheduledRun, workingDirectory: String) throws -> NativeInstructionWorkDraft {
        var references = ["schedule:" + run.id]
        if let mail = run.resolvedMail {
            references.append(mail.reference.sourceReference)
        }
        let draft = NativeInstructionWorkDraft(
            parentTaskID: .init(rawValue: stableID(run.id, namespace: "task")),
            workPackageID: .init(rawValue: stableID(run.id, namespace: "package")),
            title: run.actionSnapshot.title, taskInstruction: run.actionSnapshot.instruction,
            sourceReferences: references,
            writeBoundaries: run.actionSnapshot.mailWorkRequest?.writeBoundaries ?? [
                workingDirectory,
                "Nur im zugeordneten Projekt-Worktree arbeiten; fremde Änderungen und laufende Arbeit erhalten.",
                "Keine Veröffentlichung, produktive Bereitstellung oder externen Nachrichten aus dem Termin ableiten.",
            ],
            acceptanceCriteria: run.actionSnapshot.mailWorkRequest?.acceptanceCriteria ?? [
                "Das Ergebnis erfüllt den gespeicherten Nutzerauftrag "
                    + "und nennt konkrete Prüfbelege und offene Grenzen.",
            ],
            expectedReturn: "Ergebnis, betroffene Dateien oder Quellen, Prüfbelege und verbleibende Grenzen.",
        )
        try draft.validate()
        return draft
    }

    private static func stableID(_ runID: String, namespace: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(("cockpit-scheduled-work|" + namespace + "|" + runID).utf8)))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15],
        ))
    }
}
