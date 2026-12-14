import CodexAPI
import CompanionAPI
import CoreDomain
import Foundation

/// Short-lived projections of original native F/B observations for the Companion snapshot.
/// They are presentation data only: every bound effect re-reads the original lease before use.
@MainActor
final class CockpitCompanionBindingSnapshots {
    static let shared = CockpitCompanionBindingSnapshots()

    struct Observation {
        let binding: CompanionSessionBinding
        let nativeWork: CodexNativeWorkSnapshot
        let isCurrent: @MainActor () -> Bool
    }

    private var values: [SessionID: Observation] = [:]
    private var retryAfter: [SessionID: Date] = [:]
    private var activeReads: [SessionID: UUID] = [:]
    private var nextRefreshIndex = 0
    private static let refreshLeadTime: TimeInterval = 15
    /// A binding now outlives CloudKit's refusals (`CompanionMirrorLease`); its native work does not:
    /// the iPhone calls that outdated after 90 s, so the read keeps its old pace.
    private static let nativeWorkRefresh: TimeInterval = 45
    /// Twelve per five-second tick covers roughly 100 originals per refresh.
    /// Larger fleets need a native bulk read instead of increasing per-tick work without a bound.
    private static let maximumReadsPerRefresh = 12

    func refresh(
        sessions: [WorkspaceSession], workAllowed: Bool,
        isEligible: (WorkspaceSession) -> Bool,
        projectPath: (WorkspaceSession) -> String = { $0.path },
        leadBindingID: (WorkspaceSession) -> UUID?,
        read: @MainActor (WorkspaceSession, UUID?) async -> Observation?,
        now: Date = Date(),
    ) async {
        let startedAt = Date()
        guard workAllowed else {
            reset()
            return
        }
        let eligible = sessions.filter(isEligible)
        let eligibleByID = Dictionary(eligible.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        prune(eligibleByID, projectPath: projectPath, leadBindingID: leadBindingID, now: now)
        guard !eligible.isEmpty else {
            nextRefreshIndex = 0
            return
        }
        let count = min(Self.maximumReadsPerRefresh, eligible.count)
        for offset in 0 ..< count {
            let session = eligible[(nextRefreshIndex + offset) % eligible.count]
            if values[session.id]
                .map({ now.timeIntervalSince($0.nativeWork.capturedAt) < Self.nativeWorkRefresh }) == true
                || retryAfter[session.id].map({ $0 > now }) == true {
                continue
            }
            let expectedLead = leadBindingID(session)
            let readID = UUID(); activeReads[session.id] = readID
            let observed = await read(session, expectedLead)
            guard activeReads[session.id] == readID else { continue }
            activeReads[session.id] = nil
            guard let current = observed,
                  Self.matches(
                      current, session: session, projectPath: projectPath(session),
                      leadBindingID: expectedLead,
                      now: now.addingTimeInterval(Date().timeIntervalSince(startedAt)),
                  ) else {
                values[session.id] = nil
                retryAfter[session.id] = now
                    .addingTimeInterval(Date().timeIntervalSince(startedAt) + Self.refreshLeadTime)
                continue
            }
            store(current, for: session.id)
            retryAfter[session.id] = nil
        }
        nextRefreshIndex = (nextRefreshIndex + count) % eligible.count
    }

    private func reset() {
        values = [:]; retryAfter = [:]; activeReads = [:]
    }

    private func prune(
        _ eligible: [SessionID: WorkspaceSession], projectPath: (WorkspaceSession) -> String,
        leadBindingID: (WorkspaceSession) -> UUID?, now: Date,
    ) {
        values = values.filter { sessionID, observed in
            guard let session = eligible[sessionID] else { return false }
            return Self.matches(
                observed, session: session, projectPath: projectPath(session),
                leadBindingID: leadBindingID(session), now: now,
            )
        }
        retryAfter = retryAfter.filter { eligible[$0.key] != nil && $0.value > now }
        activeReads = activeReads.filter { eligible[$0.key] != nil }
    }

    private func store(_ current: Observation, for id: SessionID) {
        if let previous = values[id], previous.isCurrent(), previous.binding.revision == current.binding.revision,
           previous.nativeWork.capturedAt > current.nativeWork.capturedAt {
            return
        }
        values[id] = current
    }

    func observation(
        for session: WorkspaceSession, workAllowed: Bool, isEligible: (WorkspaceSession) -> Bool,
        projectPath: String? = nil, leadBindingID: UUID?, now: Date = Date(),
    ) -> Observation? {
        // Missing or stale originals cannot publish; avoid repeating project/symlink checks for them.
        guard workAllowed, let value = values[session.id],
              Self.matches(
                  value, session: session, projectPath: projectPath ?? session.path,
                  leadBindingID: leadBindingID, now: now,
              ), isEligible(session) else { return nil }
        return value
    }

    func binding(
        for session: WorkspaceSession, workAllowed: Bool, isEligible: (WorkspaceSession) -> Bool,
        projectPath: String? = nil, leadBindingID: UUID?, now: Date = Date(),
    ) -> CompanionSessionBinding? {
        observation(
            for: session, workAllowed: workAllowed, isEligible: isEligible,
            projectPath: projectPath, leadBindingID: leadBindingID, now: now,
        )?.binding
    }

    static func matches(
        _ observed: Observation, session: WorkspaceSession, projectPath: String? = nil,
        leadBindingID: UUID? = nil,
        now: Date,
    ) -> Bool {
        let binding = observed.binding
        return observed.isCurrent() && observed.nativeWork.isFresh(now: now)
            && observed.nativeWork.matches(
                accountID: session.accountID, historyAccountID: session.effectiveHistoryAccountID,
                threadID: binding.threadID, runtimeIdentifier: binding.backendGeneration,
            ) && binding.isCurrent(now: now) && binding.sessionID == session.id.rawValue
            && binding.projectID == session.projectID.rawValue && binding.projectPath == (projectPath ?? session.path)
            && binding.accountID == session.accountID.rawValue
            && binding.historyAccountID == session.effectiveHistoryAccountID.rawValue
            && binding.threadID == session.threadID && binding.leadBindingID == leadBindingID
    }
}
