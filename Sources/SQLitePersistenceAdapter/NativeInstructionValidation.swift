import CoreDomain
import Foundation

enum NativeInstructionStoreError: LocalizedError {
    case invalidRecord
    case invalidTransition
    case corruptRecord
    case pendingLimit

    var errorDescription: String? {
        switch self {
        case .invalidRecord: "Ungültiger nativer Auftrag; keine Eingabe gesendet."
        case .invalidTransition: "Ungültiger Auftragsübergang; keine Eingabe gesendet."
        case .corruptRecord: "Der gespeicherte native Auftrag ist inkonsistent."
        case .pendingLimit: "Die native Warteschlange ist voll. Bitte wartende Aufträge prüfen."
        }
    }
}

enum NativeInstructionValidation {
    static func intentID(_ value: String) throws {
        guard bounded(value, bytes: NativeInstructionRecord.maximumIntentIDBytes) else {
            throw NativeInstructionStoreError.invalidRecord
        }
    }

    static func newRecord(_ record: NativeInstructionRecord) throws {
        try receipt(record.receipt)
        try body(record)
        let receipt = record.receipt
        let legacyUnknown = receipt.phase == .unknown && receipt.authorizationScope == "legacy-recovery"
            && receipt.authorizationID == nil && receipt.target.runtimeRevision == nil
            && receipt.intentID == "legacy:" + receipt.receiptID.uuidString
        guard receipt.revision == 0, receipt.phase == .waiting || legacyUnknown,
              record.receipt.observedThreadID == nil, record.receipt.nativeTurnID == nil,
              record.receipt.sendingAt == nil, record.receipt.baselineTurnIDs == nil,
              receipt.launchState == nil || receipt.launchState == .planned,
              receipt.launchBeganAt == nil, receipt.observedRuntimeRevision == nil,
              receipt.recoveredFromRuntimeRevision == nil, receipt.goalObservation == nil,
              receipt.projectLeadRuntimeRevision == nil, receipt.unsentRedeliveryAt == nil
        else { throw NativeInstructionStoreError.invalidRecord }
    }

    static func body(_ record: NativeInstructionRecord) throws {
        guard bounded(record.text, bytes: NativeInstructionRecord.maximumTextBytes),
              bounded(record.senderIdentifier, bytes: 1024)
        else { throw NativeInstructionStoreError.invalidRecord }
        do { try record.workDraft?.validate() }
        catch { throw NativeInstructionStoreError.invalidRecord }
    }

    static func receipt(_ receipt: NativeInstructionReceipt) throws {
        try launch(receipt)
        try goal(receipt)
        try projectLead(receipt)
        try workerReport(receipt)
        guard bounded(receipt.intentID, bytes: NativeInstructionRecord.maximumIntentIDBytes),
              receipt.payloadDigest.utf8.count == 64,
              receipt.payloadDigest.utf8.allSatisfy({ (48 ... 57).contains($0) || (97 ... 102).contains($0) }),
              receipt.revision >= 0,
              receipt.queuedAt.timeIntervalSince1970.isFinite,
              receipt.updatedAt.timeIntervalSince1970.isFinite,
              receipt.updatedAt >= receipt.queuedAt,
              receipt.sendingAt.map({
                  $0.timeIntervalSince1970.isFinite && $0 >= receipt.queuedAt && $0 <= receipt.updatedAt
              }) ?? true,
              receipt.unsentRedeliveryAt.map({
                  $0.timeIntervalSince1970.isFinite && $0 >= receipt.queuedAt && $0 <= receipt.updatedAt
              }) ?? true,
              (receipt.baselineTurnIDs?.count ?? 0) <= 20,
              receipt.baselineTurnIDs?.allSatisfy({ bounded($0, bytes: 1024) }) ?? true,
              bounded(receipt.target.engineIdentifier, bytes: 128),
              optional(receipt.target.threadID, bytes: 1024),
              optional(receipt.target.runtimeRevision, bytes: 4096),
              optional(receipt.recoveredFromRuntimeRevision, bytes: 4096),
              optional(receipt.observedThreadID, bytes: 1024),
              optional(receipt.nativeTargetTurnID, bytes: 1024),
              optional(receipt.nativeTurnID, bytes: 1024),
              optional(receipt.authorizationID, bytes: 1024),
              optional(receipt.authorizationScope, bytes: 128),
              receipt.detail.map({ $0.utf8.count <= 8192 }) ?? true
        else { throw NativeInstructionStoreError.invalidRecord }
    }

    private static func workerReport(_ receipt: NativeInstructionReceipt) throws {
        guard let authority = receipt.workerReportAuthority else {
            guard receipt.authorizationScope != "worker-report" else { throw NativeInstructionStoreError.invalidRecord }
            return
        }
        guard receipt.authorizationScope == "worker-report", receipt.authorizationID != nil,
              receipt.projectLead == nil, receipt.launchPlan == nil, receipt.goalRequest == nil,
              bounded(authority, bytes: NativeInstructionReceipt.maximumWorkerReportAuthorityBytes),
              Data(base64Encoded: authority) != nil else { throw NativeInstructionStoreError.invalidRecord }
    }

    private static func projectLead(_ receipt: NativeInstructionReceipt) throws {
        guard let lead = receipt.projectLead else {
            guard receipt.projectLeadRuntimeRevision == nil else { throw NativeInstructionStoreError.invalidRecord }
            return
        }
        guard lead.owns(receipt.target), bounded(lead.threadID, bytes: 1024), receipt.launchPlan == nil,
              receipt.authorizationID != nil,
              optional(receipt.projectLeadRuntimeRevision, bytes: 4096),
              receipt.target.runtimeRevision == nil || receipt.projectLeadRuntimeRevision == nil,
              ![.sending, .submitted, .accepted, .resultSubmitted, .verified].contains(receipt.phase)
              || receipt.dispatchRuntimeRevision != nil else { throw NativeInstructionStoreError.invalidRecord }
    }

    private static func goal(_ receipt: NativeInstructionReceipt) throws {
        guard let request = receipt.goalRequest else {
            guard receipt.goalObservation == nil else { throw NativeInstructionStoreError.invalidRecord }
            return
        }
        guard digest(request.objectiveDigest), receipt.launchPlan == nil,
              receipt.target.engineIdentifier == "codex",
              bounded(receipt.target.threadID ?? "", bytes: 1024),
              bounded(receipt.target.runtimeRevision ?? "", bytes: 4096) else {
            throw NativeInstructionStoreError.invalidRecord
        }
        try goalInputBinding(receipt)
        guard let observation = receipt.goalObservation else { return }
        guard [.accepted, .resultSubmitted, .verified].contains(receipt.phase),
              receipt.observedThreadID == receipt.target.threadID,
              bounded(receipt.nativeTurnID ?? "", bytes: 1024),
              digest(observation.objectiveDigest), observation.objectiveDigest == request.objectiveDigest,
              let sendingAt = receipt.sendingAt, sendingAt.timeIntervalSince1970.isFinite,
              sendingAt.timeIntervalSince1970 >= Double(Int64.min),
              sendingAt.timeIntervalSince1970 < Double(Int64.max),
              observation.createdAt >= Int64(sendingAt.timeIntervalSince1970),
              observation.observedAt.timeIntervalSince1970.isFinite,
              observation.observedAt >= sendingAt, observation.observedAt <= receipt.updatedAt,
              Double(observation.createdAt) <= observation.observedAt.timeIntervalSince1970 else {
            throw NativeInstructionStoreError.invalidRecord
        }
    }

    private static func goalInputBinding(_ receipt: NativeInstructionReceipt) throws {
        if [.sending, .submitted, .unknown, .accepted, .resultSubmitted, .verified].contains(receipt.phase) {
            guard receipt.sendingAt != nil, receipt.observedThreadID == receipt.target.threadID else {
                throw NativeInstructionStoreError.invalidRecord
            }
        }
        if [.accepted, .resultSubmitted, .verified].contains(receipt.phase) {
            guard bounded(receipt.nativeTurnID ?? "", bytes: 1024) else {
                throw NativeInstructionStoreError.invalidRecord
            }
        }
    }

    private static func launch(_ receipt: NativeInstructionReceipt) throws {
        guard let plan = receipt.launchPlan else {
            guard receipt.launchState == nil, receipt.launchBeganAt == nil,
                  receipt.observedRuntimeRevision == nil, receipt.recoveredFromRuntimeRevision == nil else {
                throw NativeInstructionStoreError.invalidRecord
            }
            return
        }
        guard bounded(plan.handoffID, bytes: 1024), plan.handoffID == receipt.intentID,
              digest(plan.contractDigest), plan.workingDirectory.hasPrefix("/"),
              bounded(plan.workingDirectory, bytes: 4096), bounded(plan.providerIdentifier, bytes: 128),
              receipt.target.engineIdentifier == (plan.providerIdentifier == "claude" ? "claude" : "codex"),
              bounded(plan.model, bytes: 256), bounded(plan.reasoningEffort, bytes: 64),
              optional(plan.parentThreadID, bytes: 1024),
              optional(plan.branch, bytes: 1024),
              (plan.parentSessionID == nil) == (plan.parentAccountID == nil),
              plan.parentSessionID != nil || plan.parentThreadID == nil,
              plan.requestedGoalDigest.map(digest) ?? true,
              receipt.target.runtimeRevision == nil, receipt.target.threadID == nil,
              let state = receipt.launchState,
              receipt.launchBeganAt.map({ $0 >= receipt.queuedAt && $0 <= receipt.updatedAt }) ?? (state == .planned),
              state == .planned ? receipt.launchBeganAt == nil : receipt.launchBeganAt != nil,
              state == .bound ? bounded(receipt.observedRuntimeRevision ?? "", bytes: 4096)
              : receipt.observedRuntimeRevision == nil,
              state == .bound || receipt.observedThreadID == nil && receipt.nativeTurnID == nil,
              receipt.recoveredFromRuntimeRevision == nil || state == .bound
              && receipt.recoveredFromRuntimeRevision != receipt.observedRuntimeRevision,
              receipt.phase == .waiting || [.rejected, .failed].contains(receipt.phase) || state == .bound else {
            throw NativeInstructionStoreError.invalidRecord
        }
    }

    private static func digest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }

    private static func bounded(_ value: String, bytes: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= bytes && !value.utf8.contains(0)
    }

    private static func optional(_ value: String?, bytes: Int) -> Bool {
        value.map { bounded($0, bytes: bytes) } ?? true
    }
}
