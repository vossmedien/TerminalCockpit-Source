import Foundation

/// The data, profile and catalog checks of the saving mode. Extracted so both declarations stay
/// within the size limits.
extension SpendingPolicy {
    static func ownProviderDataRefusal(
        _ request: SpendingRequest, profile: WorkerProfile, model: SpendingModel,
    ) -> SpendingRefusal? {
        if request.dataClass.needsRelease, request.dataReleasedAt == nil {
            return .dataClassLocked(request.dataClass)
        }
        if request.dataClass.rank > profile.dataClassCeiling.rank {
            return .dataClassAboveCeiling(request.dataClass, ceiling: profile.dataClassCeiling)
        }
        if request.dataClass == .customer, model.isFree {
            return .freeModelNotAllowed(request.dataClass, model: model.id)
        }
        return nil
    }

    /// The data rule for a bound lead and the orchestrator itself: the same checks on the project
    /// class and the target's recorded policy, without the worker profile's own policy and ceiling.
    /// Neither profile nor cost rule may loosen the data boundary (review 7, blocker 2).
    static func dataRefusalWithoutProfile(_ request: SpendingRequest) -> SpendingRefusal? {
        guard let confirmed = catalogEntry(provider: request.provider, model: request.model, in: request.catalog) else {
            return .dataPolicyNotAllowed(request.dataClass, .unknown)
        }
        if confirmed.isOwnProvider {
            if request.dataClass.needsRelease, request.dataReleasedAt == nil {
                return .dataClassLocked(request.dataClass)
            }
            if request.dataClass == .customer, confirmed.isFree {
                return .freeModelNotAllowed(request.dataClass, model: confirmed.id)
            }
            return nil
        }
        guard let policy = confirmed.dataPolicy else {
            return .dataPolicyNotAllowed(request.dataClass, .unknown)
        }
        guard policy != .unknown else { return .dataPolicyNotAllowed(request.dataClass, .unknown) }
        if request.dataClass.needsRelease, request.dataReleasedAt == nil {
            return .dataClassLocked(request.dataClass)
        }
        if [.customer, .privateData, .secret].contains(request.dataClass), policy != .zeroRetention {
            return .dataPolicyNotAllowed(request.dataClass, policy)
        }
        if request.dataClass.needsRelease, policy == .training {
            return .dataPolicyNotAllowed(request.dataClass, policy)
        }
        if request.dataClass == .customer, confirmed.isFree {
            return .freeModelNotAllowed(request.dataClass, model: confirmed.id)
        }
        return nil
    }

    /// The exact model a start would run must be in the account's catalog; an unconfirmed target is not
    /// a cheap run, also not under a one-off approval.
    static func targetRefusal(_ request: SpendingRequest) -> SpendingRefusal? {
        guard let model = request.model, !model.isEmpty, let provider = request.provider else {
            return .notConfirmed(model: request.model, detail: "Der Start nennt kein aufgelöstes Modell.")
        }
        guard catalogEntry(provider: provider, model: model, in: request.catalog) != nil else {
            return .notConfirmed(model: model, detail: "Der Katalog des Kontos bestätigt das Zielmodell nicht.")
        }
        return nil
    }

    static func catalogEntry(
        provider: String?, model: String?, in catalog: [SpendingModel],
    ) -> SpendingModel? {
        guard let provider, let model, !model.isEmpty else { return nil }
        let wanted = provider.lowercased()
        let bare = WorkerProfile.bareModel(model, provider: wanted)
        return catalog.first { Self.matches($0, provider: wanted, bare: bare) }
    }

    /// Catalog IDs may carry the provider prefix (`opencode/deepseek-v4.1-flash-free`); the profile may
    /// name the bare model. Compare both by their model part, never by the raw string (review 7, W1).
    static func matches(_ entry: SpendingModel, provider: String, bare: String) -> Bool {
        entry.provider.lowercased() == provider
            && WorkerProfile.bareModel(entry.id, provider: entry.provider.lowercased()) == bare
    }

    static func escalationNote(
        _ escalation: SpendingEscalationGrant?, request: SpendingRequest, profile: WorkerProfile,
    ) -> String? {
        guard let escalation, escalation.permits(delegation: request.delegationID, projectID: request.projectID)
        else { return nil }
        let model = request.model ?? "-"
        let granted = escalation.grantedAt.formatted(.iso8601)
        return "Einmalige teurere Freigabe des Nutzers (\(escalation.reason)): "
            + "\(request.provider ?? "-")/\(model) statt \(profile.providerID)/\(profile.modelID), "
            + "erteilt \(granted)."
    }
}
