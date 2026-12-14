import CoreDomain
import Foundation

extension CockpitRootView {
    /// A durable, first-in-line user reply to its project lead does not wait behind the general
    /// relay throttle once. A waiting receipt keeps its marker so an unavailable native lease
    /// falls back to the existing per-session delay before another attempt.
    static func bypassesInputThrottle(
        _ entry: CockpitQueuedInput, record: NativeInstructionRecord?, userChannelOpen: Bool = false,
        attemptedIntentIDs: inout Set<String>,
    ) -> Bool {
        guard let record, isDirectUserLeadInput(entry, record: record)
            || isNativeHandbackInput(entry, record: record)
            || isNativeChannelInput(entry, record: record, userChannelOpen: userChannelOpen)
        else { return false }
        return attemptedIntentIDs.insert(record.receipt.intentID).inserted
    }

    /// Ordering only: the native lane still renews the full original-report authority before effects.
    static func isNativeHandbackInput(_ entry: CockpitQueuedInput, record: NativeInstructionRecord) -> Bool {
        entry.sender == .peer && !entry.legacyDeliveryUncertain && entry.nativeIntentID == record.receipt.intentID
            && entry.id == record.receipt.receiptID && entry.text == record.text
            && record.receipt.phase == .waiting && record.senderIdentifier == SessionInputSender.peer.rawValue
            && record.receipt.authorizationScope == "lead-handback" && record.receipt.launchPlan == nil
            && record.receipt.target.engineIdentifier == "codex"
    }

    static func isDirectUserLeadInput(_ entry: CockpitQueuedInput, record: NativeInstructionRecord) -> Bool {
        entry.sender == .user && !entry.legacyDeliveryUncertain && entry.nativeIntentID == record.receipt.intentID
            && record.receipt.phase == .waiting && record.senderIdentifier == SessionInputSender.user.rawValue
            && record.receipt.launchPlan == nil && record.receipt.projectLead != nil
            && isDirectNativeUserInstructionScope(record.receipt.authorizationScope)
            && (record.receipt.authorizationScope != CockpitCompanionQueuedInstructions.directScope
                || (entry.id == record.receipt.receiptID && entry.text == record.text
                    && companionNativeUserInstructionIsOriginal(record)))
    }

    /// A sleeping lead wakes at once for these; notes and notices gather into one wake (ADR 0042).
    static func wakesLeadAtOnce(_ entry: CockpitQueuedInput) -> Bool {
        entry.sender == .user || entry.sender == .orchestrator
            || entry.nativeIntentID?.hasPrefix("worker-report:") == true
            || entry.nativeIntentID?.hasPrefix("external-report-lead:") == true
    }

    /// Ordering only, like the Codex lane below: the own channel renews the full authority first.
    static func isNativeChannelInput(
        _ entry: CockpitQueuedInput, record: NativeInstructionRecord, userChannelOpen: Bool = false,
    ) -> Bool {
        !entry.legacyDeliveryUncertain && entry.nativeIntentID == record.receipt.intentID
            && entry.id == record.receipt.receiptID && entry.text == record.text
            && entry.sender.rawValue == record.senderIdentifier
            && (entry.sender == .user ? userChannelOpen && takesUserChannel(record) : takesNativeChannel(record))
    }

    /// A Codex lead takes a direct user message natively (steer or new turn), busy or not, so it
    /// does not wait behind a worker report or note that needs a free terminal input. A Claude tile
    /// takes a report, the orchestrator's message or a note over its own channel the same way, so
    /// it does not wait behind a typed input that needs its free composer, while that channel is open.
    static func nextInput(
        _ queue: [CockpitQueuedInput], codex: Bool, records: [String: NativeInstructionRecord],
        nativePeerSession: SessionID? = nil, channelOpen: Bool = false, userChannelOpen: Bool = false,
        declined: Set<String> = [],
    ) -> CockpitQueuedInput? {
        guard codex else {
            guard channelOpen else { return queue.first }
            // Peers pass a typed input. So does the user's text, except their own earlier words that must be
            // typed (`/clear`, then the next task); a schedule or work package only waits for a free input.
            var userWordsHeld = false
            return queue.first { entry in
                let record = entry.nativeIntentID.flatMap { records[$0] }
                let onChannel = record.map {
                    !declined.contains($0.receipt.intentID)
                        && isNativeChannelInput(entry, record: $0, userChannelOpen: userChannelOpen)
                } ?? false
                defer { userWordsHeld = userWordsHeld || (!onChannel && record.map(isUserWords) == true) }
                return onChannel && !(entry.sender == .user && userWordsHeld)
            } ?? queue.first
        }
        return queue.first { entry in
            entry.nativeIntentID.flatMap { records[$0] }.map { isDirectUserLeadInput(entry, record: $0) } ?? false
        } ?? queue.first { entry in
            entry.nativeIntentID.flatMap { records[$0] }.map { isNativeHandbackInput(entry, record: $0) } ?? false
        } ?? nativePeerSession.flatMap { session in
            queue.first { entry in
                guard entry.sender == .peer, !entry.legacyDeliveryUncertain,
                      let intent = entry.nativeIntentID, let record = records[intent],
                      record.receipt.receiptID == entry.id, record.text == entry.text,
                      record.senderIdentifier == SessionInputSender.peer.rawValue,
                      record.receipt.target.sessionID == session, record.receipt.target.engineIdentifier == "codex",
                      record.receipt.phase == .waiting, record.receipt.launchPlan == nil,
                      ["external-note", "session-note", "lead-handback"].contains(record.receipt.authorizationScope)
                else { return false }
                return true
            }
        } ?? queue.first
    }
}
