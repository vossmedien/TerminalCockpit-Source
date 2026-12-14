import Foundation

public extension NativeInstructionReceipt {
    /// How long an unresolved receipt can still be proven; past it the proof will not come.
    static let staleRetirementAge: TimeInterval = 72 * 60 * 60
    static let heldPeerDetail = "Die Session hält die Nachricht zur Freigabe in der Kachel."
    static let retiredOrphanedHeldPrefix = "HELD_PEER_BRIEF_RETIRED: "
    static let retiredStaleDetail = "STALE_RECEIPT_RETIRED: "
        + "Start oder Zustellung blieb ungeklärt; der Beleg ist geschlossen. "
        + "Keine native Annahme belegt, kein erneuter Versand."

    var isHeldPeerBrief: Bool {
        phase == .submitted && detail == Self.heldPeerDetail
    }

    /// An orphaned `.held` peer brief whose target tile closed or exited can never be approved there.
    func canRetireOrphanedHeld() -> Bool {
        isHeldPeerBrief
    }

    /// Sent or started long ago with no proof either way. Nothing here can be sent again, so closing
    /// it only ends the probing and the fences it still holds. A plain waiting input may still go out.
    /// The age counts from the last change: what waited for days and went out today has its proof ahead
    /// of it. A lead's start that never went out belongs to its resolver, which decides over a second
    /// lead; once sent, that resolver no longer takes it.
    func canRetireAsStale(at date: Date) -> Bool {
        guard date.timeIntervalSince(updatedAt) >= Self.staleRetirementAge,
              authorizationScope != ProjectLeadAssignment.instructionScope || sendingAt != nil
        else { return false }
        return [.submitted, .unknown].contains(phase) || (phase == .waiting && launchPlan != nil)
    }
}

extension NativeInstructionReceipt {
    /// Only phase, detail, revision and time change; the receipt keeps what it proved and what it did not.
    func retiresAsStale(into next: Self) -> Bool {
        guard canRetireAsStale(at: next.updatedAt), next.phase == .failed,
              next.detail == Self.retiredStaleDetail, next.updatedAt >= updatedAt,
              revision < Int.max, next.revision == revision + 1 else { return false }
        var expected = self
        expected.phase = .failed
        expected.detail = Self.retiredStaleDetail
        expected.revision = next.revision
        expected.updatedAt = next.updatedAt
        return expected == next
    }

    /// Only phase, detail, revision and time change when retiring an orphaned `.held` peer brief.
    func retiresOrphanedHeld(into next: Self) -> Bool {
        guard canRetireOrphanedHeld(), next.phase == .failed,
              next.detail?.hasPrefix(Self.retiredOrphanedHeldPrefix) == true,
              next.updatedAt >= updatedAt, revision < Int.max, next.revision == revision + 1 else { return false }
        var expected = self
        expected.phase = .failed
        expected.detail = next.detail
        expected.revision = next.revision
        expected.updatedAt = next.updatedAt
        return expected == next
    }
}
