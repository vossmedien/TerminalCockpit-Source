import CoreDomain
import Foundation
import SessionFeature

/// Explicit, opt-in policy for moving one exhausted Codex account to one named replacement.
/// It deliberately has no default: a model selection and both account identities are required.
struct CockpitAccountExhaustionFallbackPolicy: Codable, Equatable {
    let sourceAccountID: AccountID
    let targetAccountID: AccountID
    let model: String
    let reasoningEffort: String
    let enabled: Bool
    var sourceRemainingPercent: Int?
    var allowsExistingCredits: Bool?
    var includesAllSessions: Bool?
    var preservesModel: Bool?
    var allowsNativeGoalRecreation: Bool?

    var selection: SessionModelSelection {
        .init(model: model, reasoningEffort: reasoningEffort)
    }

    static let key = "cockpit.sessions.account-exhaustion-fallback-policy"
    static let globalKey = "cockpit.sessions.global-account-failover-policy"
    static let triggeredKey = "cockpit.sessions.triggered-global-account-failover-policy"

    static func load(key: String = key) -> Self? {
        guard let data = UserDefaults.cockpit.data(forKey: key),
              let policy = try? JSONDecoder().decode(Self.self, from: data),
              policy.enabled,
              policy.sourceAccountID != policy.targetAccountID,
              policy.sourceRemainingPercent.map({ (0 ... 100).contains($0) }) ?? true,
              !policy.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !policy.reasoningEffort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return policy
    }

    static func save(_ policy: Self?, key: String = key) {
        guard let policy, let data = try? JSONEncoder().encode(policy) else {
            UserDefaults.cockpit.removeObject(forKey: key)
            return
        }
        UserDefaults.cockpit.set(data, forKey: key)
    }
}

/// Crash-safe progress only. The persisted workspace account is the authoritative completed state;
/// receipts retain the source/target identity and a non-sensitive failure for a later retry.
struct CockpitAccountExhaustionFallbackReceipt: Codable, Equatable {
    let sourceAccountID: AccountID
    let sourceThreadID: String
    let targetAccountID: AccountID
    let model: String
    let reasoningEffort: String
    let sourceGoalStatus: String?
    var attemptedAt: Date
    var completedAt: Date?
    var lastError: String?
}

@MainActor
enum CockpitAccountExhaustionFallbackReceipts {
    static let key = "cockpit.sessions.account-exhaustion-fallback-receipts"

    static func load(_ sessionID: SessionID) -> CockpitAccountExhaustionFallbackReceipt? {
        all()[sessionID.rawValue.uuidString]
    }

    static func begin(
        _ sessionID: SessionID, source: WorkspaceSession,
        policy: CockpitAccountExhaustionFallbackPolicy, sourceGoalStatus: String?,
    ) {
        save(.init(
            sourceAccountID: source.accountID,
            sourceThreadID: source.threadID ?? "",
            targetAccountID: policy.targetAccountID,
            model: policy.model,
            reasoningEffort: policy.reasoningEffort,
            sourceGoalStatus: sourceGoalStatus,
            attemptedAt: Date(), completedAt: nil, lastError: nil,
        ), for: sessionID)
    }

    static func reconcile(
        visibleSessions: [WorkspaceSession], policy: CockpitAccountExhaustionFallbackPolicy,
    ) {
        for session in visibleSessions where session.accountID == policy.targetAccountID {
            guard var receipt = load(session.id), receipt.completedAt == nil,
                  policy.includesAllSessions == true || receipt.sourceAccountID == policy.sourceAccountID,
                  receipt.targetAccountID == policy.targetAccountID,
                  receipt.sourceThreadID == session.threadID
            else { continue }
            receipt.completedAt = Date()
            receipt.lastError = nil
            save(receipt, for: session.id)
        }
    }

    static func complete(_ sessionID: SessionID) {
        guard var receipt = load(sessionID) else { return }
        receipt.completedAt = Date()
        receipt.lastError = nil
        save(receipt, for: sessionID)
    }

    static func failed(_ sessionID: SessionID, error: Error) {
        guard var receipt = load(sessionID) else { return }
        receipt.lastError = error.localizedDescription
        save(receipt, for: sessionID)
    }

    private static func save(_ receipt: CockpitAccountExhaustionFallbackReceipt, for sessionID: SessionID) {
        var receipts = all()
        receipts[sessionID.rawValue.uuidString] = receipt
        guard let data = try? JSONEncoder().encode(receipts) else { return }
        UserDefaults.cockpit.set(data, forKey: key)
    }

    private static func all() -> [String: CockpitAccountExhaustionFallbackReceipt] {
        guard let data = UserDefaults.cockpit.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: CockpitAccountExhaustionFallbackReceipt].self, from: data)) ?? [:]
    }
}
