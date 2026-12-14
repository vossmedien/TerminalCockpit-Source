import CockpitInboxFeature
import Foundation
import OrchestrationFeature

@MainActor
enum CockpitNativeDeliveryDiagnostic {
    enum Site: String {
        case peerWait = "PEER_WAIT_CATCH"
        case deliveryCatch = "NATIVE_DELIVERY_CATCH"
        case reportAuthorizationCatch = "WORKER_REPORT_AUTHORIZATION_CATCH"
    }

    enum Failure: String {
        case inputNotReady = "INPUT_NOT_READY"
        case inputNotWanted = "INPUT_NOT_WANTED"
        case journalNotConfigured = "JOURNAL_NOT_CONFIGURED"
        case journalConflictingIntent = "JOURNAL_CONFLICTING_INTENT"
        case journalConcurrentTransition = "JOURNAL_CONCURRENT_TRANSITION"
        case journalInvalidTransition = "JOURNAL_INVALID_TRANSITION"
        case admissionWaiting = "EXTERNAL_ADMISSION_WAITING"
        case admissionRejected = "EXTERNAL_ADMISSION_REJECTED"
    }

    static func code(for error: Error) -> String {
        switch error {
        case is SessionInputNotReady: Failure.inputNotReady.rawValue
        case is SessionInputNotWanted: Failure.inputNotWanted.rawValue
        case NativeInstructionJournal.Failure.notConfigured: Failure.journalNotConfigured.rawValue
        case NativeInstructionJournal.Failure.conflictingIntent: Failure.journalConflictingIntent.rawValue
        case NativeInstructionJournal.Failure.concurrentTransition: Failure.journalConcurrentTransition.rawValue
        case NativeInstructionJournal.Failure.invalidTransition: Failure.journalInvalidTransition.rawValue
        case CockpitExternalNoteAdmission.waiting: Failure.admissionWaiting.rawValue
        case CockpitExternalNoteAdmission.rejected: Failure.admissionRejected.rawValue
        default: NativePeerDiagnostic.code(for: error).rawValue
        }
    }

    static func waitDetail(existing: String?, error: Error) -> String {
        // Readiness may already have persisted the exact reason before throwing its marker error.
        let genericPrefix = "Native Peer-Zustellung wartet: "
        if let existing, !existing.isEmpty {
            if !existing.hasPrefix(genericPrefix) {
                return existing
            }
            let previous = String(existing.dropFirst(genericPrefix.count))
            if Failure(rawValue: previous) != nil {
                return existing
            }
            if let code = NativePeerDiagnostic.Failure(rawValue: previous), code != .unclassified {
                return existing
            }
        }
        return genericPrefix + code(for: error)
    }

    static func record(_ site: Site, error: Error, receiptID: UUID) {
        let code = code(for: error)
        guard shouldRecord(site, code: code, receiptID: receiptID) else { return } // once per code (#149)
        CockpitOrchestrationLog.logger.notice(
            """
            native delivery site=\(site.rawValue, privacy: .public) \
            code=\(code, privacy: .public) receipt=\(receiptID, privacy: .public)
            """,
        )
    }
}
