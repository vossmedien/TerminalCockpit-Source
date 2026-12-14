import CryptoKit
import Foundation

public extension NativeInstructionRecord {
    static let retiredLegacyThrottleNoticeDetail = "LEGACY_THROTTLE_NOTICE_RETIRED: "
        + "Interner Drosselungshinweis abgeschlossen; frühere Zustellung bleibt ungeklärt. "
        + "Keine native Annahme belegt, kein erneuter Versand."

    /// Only the app's stored origin plus the complete fixed notice identify this informational
    /// payload. A user/peer quoting it, a worker report, or any instruction stays unresolved.
    var canRetireLegacyThrottleNotice: Bool {
        let old = receipt
        guard senderIdentifier == "cockpit", workDraft == nil,
              old.phase == .unknown, old.authorizationScope == "legacy-recovery",
              old.intentID == "legacy:" + old.receiptID.uuidString,
              old.authorizationID == nil, old.workerReportAuthority == nil, old.projectLead == nil,
              old.projectLeadRuntimeRevision == nil, old.goalRequest == nil, old.goalObservation == nil,
              old.launchPlan == nil, old.launchState == nil, old.launchBeganAt == nil,
              old.observedRuntimeRevision == nil, old.recoveredFromRuntimeRevision == nil,
              old.target.threadID == nil, old.target.runtimeRevision == nil,
              old.observedThreadID == nil, old.sendingAt == nil, old.baselineTurnIDs == nil,
              old.nativeTargetTurnID == nil, old.nativeTurnID == nil, old.unsentRedeliveryAt == nil
        else { return false }
        let prefix = "[Cockpit] Deine Notiz "
        let suffix = " ist nicht zugestellt: Zu viele Notizen in kurzer Zeit; stimmt euch mit weniger, "
            + "dafür vollständigen Notizen ab. Weitere abgelehnte Notizen der nächsten 10 Minuten "
            + "meldet das Cockpit nicht."
        guard text.hasPrefix(prefix), text.hasSuffix(suffix),
              text.utf8.count == prefix.utf8.count + 8 + suffix.utf8.count else { return false }
        let noteID = text.dropFirst(prefix.count).prefix(8)
        guard noteID.utf8.allSatisfy({ (48 ... 57).contains($0) || (97 ... 102).contains($0) }),
              let payload = try? JSONEncoder().encode(["legacy-recovery", text]) else { return false }
        return old.payloadDigest == SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    }

    /// The receipt-only API intentionally cannot authorize this exception: storage must validate
    /// its immutable sender/body too. Retirement proves neither delivery nor non-delivery.
    func permitsReplacement(by next: NativeInstructionReceipt) -> Bool {
        if receipt.permitsReplacement(by: next) {
            return true
        }
        guard canRetireLegacyThrottleNotice, next.phase == .rejected,
              next.detail == Self.retiredLegacyThrottleNoticeDetail else { return false }
        var expected = receipt
        expected.phase = .rejected
        expected.detail = Self.retiredLegacyThrottleNoticeDetail
        expected.revision = next.revision
        expected.updatedAt = next.updatedAt
        return expected == next && receipt.permitsReplacement(by: next, retiringLegacyNotice: true)
    }
}

public extension NativeInstructionReceipt {
    /// Recovery and safety fences retain every unresolved input until it is proven or, past
    /// `staleRetirementAge`, closed. This is neither dispatch eligibility nor authority to wake a
    /// blocked Goal.
    var isUnresolved: Bool {
        [.waiting, .sending, .submitted, .unknown].contains(phase) || needsGoalObservation
    }

    /// An unsent lead input names a conversation, not a native turn, so it can follow its lead to
    /// another account. Any trace of a send, a launch or a Goal observation keeps it where it is.
    var followsAccountTransfer: Bool {
        phase == .waiting && projectLead != nil && launchPlan == nil
            && sendingAt == nil && baselineTurnIDs == nil && nativeTargetTurnID == nil
            && nativeTurnID == nil && observedThreadID == nil && goalObservation == nil
    }

    /// The account-transfer fence: the same receipt, intent, body digest, queue time, authority,
    /// conversation and Goal request; only the lead's active account and its target move. No sent
    /// input is ever redirected to another account.
    func permitsAccountRebind(to next: Self) -> Bool {
        guard followsAccountTransfer, next.followsAccountTransfer,
              let oldLead = projectLead, let newLead = next.projectLead,
              receiptID == next.receiptID, intentID == next.intentID,
              payloadDigest == next.payloadDigest, queuedAt == next.queuedAt,
              authorizationID == next.authorizationID, authorizationScope == next.authorizationScope,
              workerReportAuthority == next.workerReportAuthority, goalRequest == next.goalRequest,
              observedRuntimeRevision == nil, next.observedRuntimeRevision == nil,
              recoveredFromRuntimeRevision == nil, next.recoveredFromRuntimeRevision == nil,
              unsentRedeliveryAt == nil, next.unsentRedeliveryAt == nil,
              oldLead.owns(target), newLead.owns(next.target),
              oldLead.id == newLead.id, oldLead.projectID == newLead.projectID,
              oldLead.sessionID == newLead.sessionID, oldLead.threadID == newLead.threadID,
              oldLead.historyAccountID == newLead.historyAccountID,
              oldLead.accountID != newLead.accountID,
              target.sessionID == next.target.sessionID, target.projectID == next.target.projectID,
              target.threadID == next.target.threadID,
              target.engineIdentifier == next.target.engineIdentifier,
              target.accountID != next.target.accountID,
              revision < Int.max, next.revision == revision + 1, next.updatedAt >= updatedAt
        else { return false }
        return true
    }

    /// The same unsent intent for the same lead on its other account. nil when the fence refuses.
    func rebindingAccount(to lead: ProjectLeadBinding, at date: Date = .now) -> Self? {
        var next = Self(
            receiptID: receiptID, intentID: intentID, payloadDigest: payloadDigest,
            target: NativeInstructionTarget(
                sessionID: target.sessionID, projectID: target.projectID, accountID: lead.accountID,
                threadID: target.threadID, engineIdentifier: target.engineIdentifier, runtimeRevision: nil,
            ),
            queuedAt: queuedAt, updatedAt: max(date, updatedAt), phase: phase, launchPlan: launchPlan,
        )
        next.sendingAt = sendingAt
        next.baselineTurnIDs = baselineTurnIDs
        next.nativeTargetTurnID = nativeTargetTurnID
        next.detail = detail
        next.nativeTurnID = nativeTurnID
        next.observedThreadID = observedThreadID
        next.authorizationID = authorizationID
        next.workerReportAuthority = workerReportAuthority
        next.authorizationScope = authorizationScope
        next.projectLead = lead
        next.projectLeadRuntimeRevision = nil
        next.goalRequest = goalRequest
        next.goalObservation = goalObservation
        next.launchState = launchState
        next.launchBeganAt = launchBeganAt
        next.observedRuntimeRevision = observedRuntimeRevision
        next.recoveredFromRuntimeRevision = recoveredFromRuntimeRevision
        next.unsentRedeliveryAt = unsentRedeliveryAt
        guard revision < Int.max else { return nil }
        next.revision = revision + 1
        return permitsAccountRebind(to: next) ? next : nil
    }

    /// Storage validates this before a compare-and-swap. Transport and native-evidence checks
    /// remain the dispatcher's responsibility; a committed phase is not evidence by itself.
    func permitsReplacement(by next: Self) -> Bool {
        permitsReplacement(by: next, retiringLegacyNotice: false) || retiresAsStale(into: next)
            || retiresOrphanedHeld(into: next)
    }

    fileprivate func permitsReplacement(by next: Self, retiringLegacyNotice: Bool) -> Bool {
        receiptID == next.receiptID && intentID == next.intentID
            && payloadDigest == next.payloadDigest && target == next.target
            && queuedAt == next.queuedAt && authorizationID == next.authorizationID
            && authorizationScope == next.authorizationScope
            && workerReportAuthority == next.workerReportAuthority
            && projectLead == next.projectLead && preservesProjectLeadRuntime(next)
            && (forwardedTo == next.forwardedTo || forwardsToCurrentLead(next))
            && launchPlan == next.launchPlan && preservesLaunchBoundary(next)
            && goalRequest == next.goalRequest && preservesGoalObservation(next)
            && revision < Int.max && next.revision == revision + 1
            && next.updatedAt >= updatedAt
            && preservesDispatchBoundary(next)
            && (Self.preservesBinding(observedThreadID, next.observedThreadID) || redeliversInFreshSession(next))
            && Self.preservesBinding(nativeTargetTurnID, next.nativeTargetTurnID)
            && Self.preservesBinding(nativeTurnID, next.nativeTurnID)
            && (target.threadID == nil || next.observedThreadID == nil || target.threadID == next.observedThreadID)
            && (phase.permits(next.phase) || retiringLegacyNotice && phase == .unknown && next.phase == .rejected)
    }

    private func preservesProjectLeadRuntime(_ next: Self) -> Bool {
        if projectLeadRuntimeRevision == next.projectLeadRuntimeRevision {
            return true
        }
        return projectLead != nil && launchPlan == nil && target.runtimeRevision == nil
            && projectLeadRuntimeRevision == nil && phase == .waiting && next.phase == .waiting
            && next.projectLeadRuntimeRevision?.isEmpty == false
    }

    private func preservesGoalObservation(_ next: Self) -> Bool {
        if let goalObservation {
            return goalObservation == next.goalObservation
        }
        guard let observation = next.goalObservation else { return true }
        guard let goalRequest, observation.objectiveDigest == goalRequest.objectiveDigest,
              [.accepted, .resultSubmitted].contains(phase),
              [.accepted, .resultSubmitted, .verified].contains(next.phase),
              let sendingAt, sendingAt.timeIntervalSince1970.isFinite,
              sendingAt.timeIntervalSince1970 >= Double(Int64.min),
              sendingAt.timeIntervalSince1970 < Double(Int64.max),
              observation.createdAt >= Int64(sendingAt.timeIntervalSince1970),
              observation.observedAt.timeIntervalSince1970.isFinite,
              observation.observedAt >= sendingAt, observation.observedAt <= next.updatedAt else { return false }
        return true
    }

    private static func preservesBinding(_ old: String?, _ new: String?) -> Bool {
        guard new?.isEmpty != true else { return false }
        return old == nil || old == new
    }

    private func preservesDispatchBoundary(_ next: Self) -> Bool {
        if next.phase == .waiting, [.sending, .unknown].contains(phase) {
            return returnsUnsentClaudeInput(next)
        }
        guard unsentRedeliveryAt == next.unsentRedeliveryAt else { return false }
        if phase == .waiting, next.phase == .sending {
            return sendingAt == nil && baselineTurnIDs == nil && nativeTargetTurnID == nil
                && next.sendingAt.map { $0 >= queuedAt && $0 <= next.updatedAt } == true
                && (next.baselineTurnIDs?.count ?? 0) <= 20
        }
        return sendingAt == next.sendingAt && baselineTurnIDs == next.baselineTurnIDs
            && nativeTargetTurnID == next.nativeTargetTurnID
    }

    private func preservesLaunchBoundary(_ next: Self) -> Bool {
        guard launchPlan != nil else {
            return next.launchState == nil && next.launchBeganAt == nil && next.observedRuntimeRevision == nil
                && next.recoveredFromRuntimeRevision == nil
        }
        guard let oldState = launchState, let newState = next.launchState,
              oldState.permits(newState), target.runtimeRevision == nil,
              preservesRuntimeBoundary(next) else { return false }
        if oldState == .planned, newState == .launching {
            guard launchBeganAt == nil, next.launchBeganAt.map({
                $0 >= queuedAt && $0 <= next.updatedAt
            }) == true else { return false }
        } else if launchBeganAt != next.launchBeganAt {
            return false
        }
        if oldState != newState, phase != .waiting {
            return false
        }
        if newState == .bound {
            guard next.launchBeganAt != nil, next.observedRuntimeRevision?.isEmpty == false else { return false }
        } else if next.observedRuntimeRevision != nil || next.observedThreadID != nil || next.nativeTurnID != nil {
            return false
        }
        return next.phase == .waiting || [.rejected, .failed].contains(next.phase) || newState == .bound
    }

    private func preservesRuntimeBoundary(_ next: Self) -> Bool {
        if recoveredFromRuntimeRevision == next.recoveredFromRuntimeRevision {
            return Self.preservesBinding(observedRuntimeRevision, next.observedRuntimeRevision)
        }
        return redeliversInFreshSession(next) || canRecoverUnsentLaunch && next.phase == .waiting
            && next.launchState == .bound
            && next.recoveredFromRuntimeRevision == observedRuntimeRevision
            && next.observedRuntimeRevision?.isEmpty == false
            && next.observedRuntimeRevision != observedRuntimeRevision
            && next.observedThreadID == nil && next.nativeTurnID == nil
    }

    /// Back to waiting with no dispatch trace: `sending` only when the dispatcher saw no byte leave
    /// (its own attempt, unlimited), `unknown` once for a Claude worker brief the transcript does
    /// not show (after a restart or a stall), marked by `unsentRedeliveryAt`.
    private func returnsUnsentClaudeInput(_ next: Self) -> Bool {
        guard target.engineIdentifier == "claude", goalRequest == nil, nativeTurnID == nil,
              next.nativeTurnID == nil, next.sendingAt == nil, next.baselineTurnIDs == nil,
              next.nativeTargetTurnID == nil else { return false }
        if phase == .sending {
            return next.unsentRedeliveryAt == unsentRedeliveryAt
        }
        return redeliversInFreshSession(next) || canRedeliverUnsentBrief
            && next.unsentRedeliveryAt.map { $0 >= (sendingAt ?? queuedAt) && $0 <= next.updatedAt } == true
    }

    var canRedeliverUnsentBrief: Bool {
        let scope = authorizationScope.map(Self.firstBriefScopes.contains) == true
        return phase == .unknown && target.engineIdentifier == "claude" && scope && goalRequest == nil
            && nativeTurnID == nil && sendingAt != nil && unsentRedeliveryAt == nil
    }

    var canRecoverUnsentLaunch: Bool {
        launchPlan != nil && launchState == .bound && phase == .waiting
            && authorizationScope == "worker-handoff" && authorizationID == intentID
            && target.engineIdentifier == "codex"
            && target.threadID == nil && observedThreadID == nil && nativeTurnID == nil
            && sendingAt == nil && baselineTurnIDs == nil && nativeTargetTurnID == nil
            && recoveredFromRuntimeRevision == nil
            && observedRuntimeRevision?.hasPrefix("native-process-") == true
    }
}

public extension NativeInstructionLaunchState {
    func permits(_ next: Self) -> Bool {
        if self == next {
            return true
        }
        switch self {
        case .planned: return next == .launching
        case .launching: return next == .bound || next == .unknown
        case .unknown: return next == .bound
        case .bound: return false
        }
    }
}

public extension NativeInstructionReceipt.Phase {
    func permits(_ next: Self) -> Bool {
        if self == next {
            return true
        }
        switch self {
        case .waiting: return next == .sending || next == .rejected || next == .failed
        // Back to waiting only under `returnsUnsentClaudeInput`.
        case .sending: return next == .submitted || next == .accepted || next == .unknown || next == .waiting
        case .submitted: return next == .accepted || next == .unknown
        case .unknown: return next == .accepted || next == .waiting
        case .accepted: return next == .resultSubmitted || next == .verified
        case .resultSubmitted: return next == .verified
        case .rejected, .failed, .verified: return false
        }
    }
}
