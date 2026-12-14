import CompanionAPI
import Foundation

extension CompanionCommandLedger {
    /// Old hosts must deduplicate a previously additive target even though they cannot retain its claim.
    static func legacyTombstones(_ previous: [UUID: Date], entries: [UUID: Entry]) -> [String: Double] {
        var retained = previous
        for (id, entry) in entries where entry.command.action.usesLegacyWireFormat
            && !entry.command.isLegacyStorageCompatible {
            retained[id] = max(retained[id] ?? .distantPast, entry.recordedAt)
        }
        return Dictionary(uniqueKeysWithValues: retained.map { ($0.key.uuidString, $0.value.timeIntervalSince1970) })
    }

    static func sameCommand(_ lhs: CompanionCommand, _ rhs: CompanionCommand) -> Bool {
        lhs.action.rawValue == rhs.action.rawValue && lhs.questionID == rhs.questionID
            && lhs.sessionID == rhs.sessionID && lhs.text == rhs.text
            && lhs.deviceName == rhs.deviceName && lhs.createdAt == rhs.createdAt
            && lhs.expiresAt == rhs.expiresAt && lhs.imageDigest == rhs.imageDigest
            && lhs.pageKey == rhs.pageKey && lhs.sourceAccountID == rhs.sourceAccountID
            && lhs.sourceThreadID == rhs.sourceThreadID && lhs.summaryTarget == rhs.summaryTarget
            && lhs.summaryRequestID == rhs.summaryRequestID && lhs.inboxMutation == rhs.inboxMutation
            && lhs.targetBinding == rhs.targetBinding && lhs.projectRequest == rhs.projectRequest
            && lhs.newSessionProject == rhs.newSessionProject
            && lhs.newSessionProvider == rhs.newSessionProvider
            && lhs.newSessionAccountID == rhs.newSessionAccountID
            && lhs.newSessionRequestID == rhs.newSessionRequestID
            && lhs.modelChange == rhs.modelChange && lhs.repairRequest == rhs.repairRequest
            && lhs.scheduleMutation == rhs.scheduleMutation
            && lhs.workflowTaskArchive == rhs.workflowTaskArchive && lhs.fileRequest == rhs.fileRequest
            && lhs.boardVerdict == rhs.boardVerdict
    }

    static func compatibleEntries(_ current: [UUID: Entry], _ old: [UUID: Entry]) -> [UUID: Entry]? {
        var merged = old
        for (id, entry) in current {
            if let previous = old[id] {
                guard sameCommand(entry.command.legacyStorageView, previous.command.legacyStorageView),
                      entry.authentication == previous.authentication else { return nil }
                merged[id] = reconcilingLegacy(entry, previous)
            } else {
                merged[id] = entry
            }
        }
        return merged
    }

    private static func reconcilingLegacy(_ current: Entry, _ old: Entry) -> Entry {
        guard current.command.isLegacyStorageCompatible else { return current }
        var merged = current
        if let previous = old.result, previous.matches(current.command),
           shouldAdopt(previous, over: current) {
            merged.result = previous
        }
        if merged.result == old.result {
            merged.published = merged.result == current.result ? current.published || old.published : old.published
        }
        merged.requestRemoved = current.requestRemoved || old.requestRemoved
        return merged
    }

    private static func shouldAdopt(_ result: CompanionCommandResult, over current: Entry) -> Bool {
        guard let previous = current.result else { return true }
        guard previous.waitsForFreeInput == true || current.restartUnknown == true
            || previous.receipt?.isUnresolved == true else { return false }
        let final = result.waitsForFreeInput != true && result.reason != .alreadyProcessed
            && result.receipt?.isUnresolved != true
        return final || (previous.waitsForFreeInput == true && result.handledAt >= previous.handledAt)
    }
}
