import CockpitInboxFeature
import CoreDomain
import Foundation

/// A manual batch changes only named fields. Missing model/effort never means a catalog default —
/// except across providers: a provider change without a named model takes that provider's own
/// standard (`adoptStandard`), because the source's model does not exist there.
struct BulkRuntimeControlRequest: Equatable, Sendable {
    var provider: RuntimeProviderID?
    var accountID: AccountID?
    var model: String?
    var reasoningEffort: String?
    var keepsOwnAccount = false
    var includesCoordinator = false
    var sandboxMode: CodexSandboxMode?
    var approvalPolicy: CodexApprovalPolicy?
    var recordsManualModelChoice = true

    var changesPermissions: Bool {
        sandboxMode != nil || approvalPolicy != nil
    }

    func permissions(from current: SessionPermissionConfiguration) -> SessionPermissionConfiguration {
        .init(
            sandboxMode: sandboxMode ?? current.sandboxMode,
            approvalPolicy: approvalPolicy ?? current.approvalPolicy,
        )
    }

    /// A provider change without a named model takes the target provider's own standard: the source's
    /// model does not exist there, so inheriting it made the switch fail as "kein Ersatzmodell gewählt".
    mutating func adoptStandard(_ standard: RuntimeModelChoice?) {
        guard model == nil, let standard else { return }
        model = standard.id
        if reasoningEffort == nil {
            reasoningEffort = standard.defaultEffort
        }
    }

    func target(
        from current: SessionRuntimeTarget, resolver: RuntimeControlResolver, origin: AccountID? = nil,
    ) throws -> SessionRuntimeTarget {
        let resolved = try resolver.resolve(
            provider: provider?.rawValue, account: accountID?.rawValue.uuidString,
            current: current, origin: origin,
        )
        let account = keepsOwnAccount && resolved.provider == current.provider ? current.accountID : resolved.accountID
        let selectedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? current.model
        // OpenCode has no selectable effort levels. Moving a Codex/Claude session to OpenCode must
        // not inherit "high"/"xhigh"; its one valid effort is "default" unless one was named.
        let inheritedEffort = resolved.provider == .openCode ? OpenCodeSessionSupport.effort : current.reasoningEffort
        let selectedEffort = reasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? inheritedEffort
        guard !selectedModel.isEmpty, selectedEffort?.isEmpty != true else {
            throw RuntimeControlResolver.Failure(message: "Modell oder Denkstufe ist leer; nichts umgestellt.")
        }
        return .init(
            provider: resolved.provider, accountID: account, model: selectedModel, reasoningEffort: selectedEffort,
        )
    }
}

enum BulkRuntimeControlSubject: Hashable, Sendable {
    case session(SessionID)
    case coordinator
}

/// One result for every selected subject, including a disappeared or unattempted session.
/// `applied` means the existing switch path returned; it is not a native/runtime acceptance claim.
struct BulkRuntimeControlReceipt: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case unchanged
        case applied
        case failed(String)
        case unconfirmed(String)
        case cancelled
    }

    let subject: BulkRuntimeControlSubject
    var outcome: Outcome
    var source: SessionRuntimeTarget?
    var target: SessionRuntimeTarget?
    var observed: SessionRuntimeTarget?
}

enum BulkRuntimeControlScope {
    /// Include a closed tile only while its process is genuinely running; never resume old jobs.
    static func eligible(
        _ sessions: [WorkspaceSession], openIDs: Set<SessionID>, runningIDs: Set<SessionID>,
    ) -> [WorkspaceSession] {
        sessions.filter { openIDs.contains($0.id) || runningIDs.contains($0.id) }
    }

    static func subjects(_ ids: [SessionID], includesCoordinator: Bool) -> [BulkRuntimeControlSubject] {
        var seen: Set<SessionID> = []
        var result = ids.filter { seen.insert($0).inserted }.map(BulkRuntimeControlSubject.session)
        if includesCoordinator {
            result.insert(.coordinator, at: 0)
        }
        return result
    }
}
