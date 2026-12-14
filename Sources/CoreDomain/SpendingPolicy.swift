import Foundation

/// Why a start was refused. The gate turns one of these into the user's language: a reason and a
/// concrete alternative, never a bare "no".
public enum SpendingRefusal: Equatable, Sendable {
    /// No profile recorded: there is no cheap worker to start.
    case noProfile
    /// The account's catalog does not confirm the resolved model or effort.
    case notConfirmed(model: String?, detail: String)
    case aboveProfile(model: String?, profile: String)
    case effortAboveProfile(effort: String?, profile: String)
    case classAboveProfile(DelegationTaskClass, maximum: DelegationTaskClass)
    case accountNotPermitted(filter: WorkerProfileAccountFilter, account: AccountID?)
    case dataClassAboveCeiling(ProjectDataClass, ceiling: ProjectDataClass)
    case dataClassLocked(ProjectDataClass)
    case dataPolicyNotAllowed(ProjectDataClass, ModelDataPolicy)
    /// A customer project never runs on a free model, even with the user's release (ADR 0039).
    case freeModelNotAllowed(ProjectDataClass, model: String?)
}

public struct SpendingPermission: Equatable, Sendable {
    public let profile: WorkerProfile
    /// One line for the start receipt: which profile applied, or which approval was used.
    public let note: String
    /// True when the run exceeded the profile under a recorded one-off user approval.
    public let usedEscalation: Bool

    public init(profile: WorkerProfile, note: String, usedEscalation: Bool = false) {
        self.profile = profile
        self.note = note
        self.usedEscalation = usedEscalation
    }
}

public enum SpendingDecision: Equatable, Sendable {
    case everyday
    case allowed(SpendingPermission)
    case refused(SpendingRefusal)
}

/// The one resolution point of the saving mode (ADR 0057). It limits the result of the existing
/// tables instead of adding a second one: an expensive model, an unconfirmed profile, a task class
/// above the profile and unreleased project data are refused, and only a recorded one-off user
/// approval may exceed the profile for cost.
public enum SpendingPolicy {
    public enum Scope: Equatable, Sendable {
        /// The delegation created a new worker; the saving mode applies.
        case newWorker
        /// A running worker's own turn: never switched mid-turn (SPAR-AC-1).
        case runningWorker
    }

    public static func resolve(
        _ request: SpendingRequest, mode: SpendingMode, profile: WorkerProfile?,
        escalation: SpendingEscalationGrant? = nil, scope: Scope = .newWorker,
    ) -> SpendingDecision {
        guard mode == .saving, scope == .newWorker else { return .everyday }
        // A bound lead and the orchestrator itself are not delegated workers: the profile never
        // routes them (ADR 0039), so only the project data and the target's recorded policy decide.
        if !request.subject.isWorker {
            if let refusal = dataRefusalWithoutProfile(request) {
                return .refused(refusal)
            }
            let neutral = profile ?? WorkerProfile(
                providerID: request.provider ?? "", modelID: request.model ?? "", effort: request.effort ?? "default",
                dataPolicy: .unknown,
            )
            return .allowed(.init(
                profile: neutral,
                note: "\(request.subject == .lead ? "Lead" : "Orchestrator"): Datenprüfung bestanden, "
                    + "Kostenprofil gilt nur für Worker.",
            ))
        }
        guard let profile else { return .refused(.noProfile) }
        if let refusal = costRefusal(request, profile: profile) {
            guard let note = escalationNote(escalation, request: request, profile: profile) else {
                return .refused(refusal)
            }
            // The approval only buys cost, never an unconfirmed model: the exact target must be in the
            // account's catalog, or the start would run a model nobody recorded (review 5, point 6).
            if let unconfirmed = targetRefusal(request) {
                return .refused(unconfirmed)
            }
            // The approval is about cost only: locked or wrongly released project data still refuses.
            if let boundary = dataRefusal(request, profile: profile) {
                return .refused(boundary)
            }
            return .allowed(.init(profile: profile, note: note, usedEscalation: true))
        }
        if let refusal = profileRefusal(request, profile: profile) {
            return .refused(refusal)
        }
        if let refusal = dataRefusal(request, profile: profile) {
            return .refused(refusal)
        }
        return .allowed(.init(profile: profile, note: "Spar-Profil \(profile.providerID)/\(profile.modelID) gilt."))
    }

    /// Cost: class, model and effort against the profile. These are the refusals a one-off user
    /// approval may lift (D4).
    private static func costRefusal(_ request: SpendingRequest, profile: WorkerProfile) -> SpendingRefusal? {
        if let taskClass = request.taskClass, taskClass.rank > profile.maxTaskClass.rank {
            return .classAboveProfile(taskClass, maximum: profile.maxTaskClass)
        }
        guard let model = request.model, !model.isEmpty else {
            return .notConfirmed(model: request.model, detail: "Der Start nennt kein aufgelöstes Modell.")
        }
        guard profile.admits(provider: request.provider, model: model) else {
            return .aboveProfile(model: model, profile: profile.modelID)
        }
        if WorkerEffortRank.rank(request.effort) > WorkerEffortRank.rank(profile.effort) {
            return .effortAboveProfile(effort: request.effort, profile: profile.effort)
        }
        return nil
    }

    /// The profile must be real: the account's catalog confirms the model and, when it lists
    /// efforts, the profile's effort. An unconfirmed profile is no cheap worker (SPAR-AC-3/4).
    private static func profileRefusal(_ request: SpendingRequest, profile: WorkerProfile) -> SpendingRefusal? {
        let provider = profile.providerID.lowercased()
        let bare = WorkerProfile.bareModel(profile.modelID, provider: provider)
        guard let confirmed = request.catalog.first(where: {
            Self.matches($0, provider: provider, bare: bare)
        }) else {
            return .notConfirmed(
                model: profile.modelID, detail: "Der Katalog des Kontos bestätigt das Profil nicht.",
            )
        }
        if !confirmed.efforts.isEmpty,
           !confirmed.efforts.contains(where: { $0.lowercased() == profile.effort.lowercased() }) {
            return .notConfirmed(
                model: profile.modelID,
                detail: "Der Katalog bietet die Stufe \(profile.effort) nicht an.",
            )
        }
        if let refusal = accountRefusal(request, profile: profile, model: confirmed) {
            return refusal
        }
        return nil
    }

    private static func accountRefusal(
        _ request: SpendingRequest, profile: WorkerProfile, model: SpendingModel,
    ) -> SpendingRefusal? {
        switch profile.accountFilter {
        case .subscriptionOnly:
            guard request.isSubscriptionAccount else {
                return .accountNotPermitted(filter: profile.accountFilter, account: request.accountID)
            }
        case .freeOnly:
            // The OpenCode Go plan is the free route's documented fallback on the same fixed,
            // already-paid account; it costs nothing per run (ADR 0057 point 8). Any other paid
            // model stays refused.
            let openCodeFallback = profile.providerID.lowercased() == "opencode"
                && request.provider?.lowercased() == "opencode-go"
                && WorkerProfile.bareModel(model.id, provider: model.provider) == "deepseek-v4.1-flash"
                && request.isSubscriptionAccount
            guard model.isFree || openCodeFallback else {
                return .notConfirmed(
                    model: profile.modelID,
                    detail: "Das Profil ist kostenlos; der Katalog führt das Modell nicht als frei.",
                )
            }
        case let .named(account):
            guard request.accountID == account else {
                return .accountNotPermitted(filter: profile.accountFilter, account: request.accountID)
            }
        }
        return nil
    }

    /// Data: the class ceiling, the release for a locked class and the recorded policy. Never lifted
    /// by the cost escalation; unknown policies stay blocked in every mode.
    private static func dataRefusal(_ request: SpendingRequest, profile: WorkerProfile) -> SpendingRefusal? {
        // The target itself must be confirmed. Inheriting the profile's record for an unknown target
        // let a Claude/Codex model with no entry run on the OpenCode profile's `zeroRetention`
        // (review 6, point 7). A target without an entry is unknown, and unknown stays blocked in
        // every mode.
        guard let confirmed = catalogEntry(provider: request.provider, model: request.model, in: request.catalog) else {
            return .dataPolicyNotAllowed(request.dataClass, .unknown)
        }
        // The user's own Claude/Codex accounts have no third-party policy record; the project's data
        // class and the existing customer-project rule are their boundary (W4).
        if confirmed.isOwnProvider {
            return ownProviderDataRefusal(request, profile: profile, model: confirmed)
        }
        guard let targetPolicy = confirmed.dataPolicy else {
            return .dataPolicyNotAllowed(request.dataClass, .unknown)
        }
        // The stricter of the profile's own record and the policy recorded for the model that really
        // sees the data applies (K6).
        let policy = targetPolicy.stricter(than: profile.dataPolicy)
        guard policy != .unknown else {
            return .dataPolicyNotAllowed(request.dataClass, .unknown)
        }
        if request.dataClass.needsRelease, request.dataReleasedAt == nil {
            return .dataClassLocked(request.dataClass)
        }
        if request.dataClass.rank > profile.dataClassCeiling.rank {
            return .dataClassAboveCeiling(request.dataClass, ceiling: profile.dataClassCeiling)
        }
        // Image, AX and network tools of a provider act on the project's screen and files. Customer,
        // private and secret data therefore only reaches a provider that records nothing (K6, review 5,
        // point 13). The decision is the zero-retention requirement instead of a tool lock, because the
        // Cockpit cannot switch off every provider tool and a start lock is the one enforceable place.
        if [.customer, .privateData, .secret].contains(request.dataClass), policy != .zeroRetention {
            return .dataPolicyNotAllowed(request.dataClass, policy)
        }
        // A provider that trains on prompts never sees data that needed the user's release (K6).
        if request.dataClass.needsRelease, policy == .training {
            return .dataPolicyNotAllowed(request.dataClass, policy)
        }
        // Customer projects never run on a training or free model (ADR 0039, SPAR-AC-8).
        if request.dataClass == .customer, confirmed.isFree {
            return .freeModelNotAllowed(request.dataClass, model: confirmed.id)
        }
        return nil
    }

    // The data rule for a model on the user's own account: the project class and its release, never a
    // third-party policy record that does not exist. A customer project still never runs on a free
    // model (ADR 0039).
}
