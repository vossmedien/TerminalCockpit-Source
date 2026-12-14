import CoreDomain
import Foundation
import OrchestrationFeature
import UserNotifications

/// A retry belongs to the exact limited source and recommended target, never a later session.
@MainActor
enum CockpitLimitSwitchOffers {
    struct Offer {
        let id = UUID()
        let source: RuntimeSwitchSourceBinding
        let lifecycleID: ObjectIdentifier
        let processIdentity: String
        let lastUserKey: Date?
        let permit: CockpitGlobalStopPermit
        let choice: CockpitLimitSwitch.Choice

        func matches(
            _ session: WorkspaceSession, lifecycleID: ObjectIdentifier,
            processIdentity: String?, lastUserKey: Date?,
        ) -> Bool {
            source == RuntimeSwitchSourceBinding(session) && self.lifecycleID == lifecycleID
                && self.processIdentity == processIdentity && self.lastUserKey == lastUserKey
        }
    }

    static var offers: [SessionID: Offer] = [:]
    static var inFlight = Set<UUID>()
    nonisolated static let categoryIdentifier = "cockpit.limit-switch"
    nonisolated static let actionIdentifier = "cockpit.limit-switch.accept"
    nonisolated static let offerKey = "limitSwitchOfferID"

    static var category: UNNotificationCategory {
        .init(identifier: categoryIdentifier, actions: [
            UNNotificationAction(
                identifier: actionIdentifier,
                title: String(localized: "Konto wechseln", bundle: .main), options: [.foreground],
            ),
            CockpitSessionNotificationActions.silenceNotificationAction,
        ], intentIdentifiers: [], options: [.customDismissAction])
    }
}

extension CockpitRootView {
    /// A failed automatic attempt still gets one notice. Its optional retry uses the same selection,
    /// but requires confirmed room on another account and never executes while preparing the notice.
    func postLimitSwitchOffer(_ part: CockpitSessionNotices.Part, for original: WorkspaceSession) async {
        let binding = RuntimeSwitchSourceBinding(original)
        guard let session = windowRegistry.hotSession(for: binding.sessionID),
              RuntimeSwitchSourceBinding(session) == binding
        else { return }
        guard let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle,
              let identity = CockpitModelCapacityRecovery.identity(session, lifecycle: lifecycle),
              let permit = CockpitGlobalStopPolicy.shared.workPermit(),
              !CockpitClaudeMigration.isRunning, limitOfferSourceIsAllowed(session, permit: permit) else {
            CockpitSessionNotices.post(part, sessionID: session.id)
            return
        }
        let lifecycleID = ObjectIdentifier(lifecycle), lastKey = lifecycle.lastUserKeystroke
        await usageController.refresh()
        let candidates = await limitOfferCandidates(excluding: session)
        guard let current = windowRegistry.hotSession(for: binding.sessionID),
              RuntimeSwitchSourceBinding(current) == binding,
              runtimeStore.runtime(for: current.id)?.lifecycle === lifecycle,
              CockpitModelCapacityRecovery.identity(current, lifecycle: lifecycle) == identity,
              lifecycle.lastUserKeystroke == lastKey, !CockpitClaudeMigration.isRunning,
              limitOfferSourceIsAllowed(current, permit: permit)
        else { return }
        CockpitLimitSwitchOffers.offers[current.id] = nil
        guard let choice = limitSwitchChoice(for: current, candidates: candidates),
              limitOfferTargetIsAvailable(choice, session: current)
        else {
            CockpitSessionNotices.post(part, sessionID: current.id)
            return
        }
        let offer = CockpitLimitSwitchOffers.Offer(
            source: binding, lifecycleID: lifecycleID, processIdentity: identity, lastUserKey: lastKey,
            permit: permit, choice: choice,
        )
        CockpitLimitSwitchOffers.offers[current.id] = offer
        CockpitSessionNotices.post(.init(
            kind: part.kind, title: part.title,
            body: part.body + "\n" + String(
                localized: "Mit \(choice.alias) · \(choice.model) fortsetzen: Konto wechseln.", bundle: .main,
            ),
            limitSwitchOfferID: offer.id,
        ), sessionID: current.id)
    }

    /// Only this button authorizes its retry. Re-read quota/login/model availability and reject a
    /// changed recommendation; an old banner must not silently switch to a different target.
    func acceptLimitSwitchOffer(_ id: UUID) async {
        guard let offer = CockpitLimitSwitchOffers.offers.values.first(where: { $0.id == id }),
              !CockpitClaudeMigration.isRunning, currentLimitOfferSource(offer) != nil,
              CockpitLimitSwitchOffers.inFlight.insert(id).inserted
        else { return }
        defer { CockpitLimitSwitchOffers.inFlight.remove(id) }
        await usageController.refresh()
        await refreshFallbackGroupCatalogs(sources: [offer.source.accountID])
        let candidates = await limitSwitchCandidates().filter {
            $0.accountID != offer.source.accountID && limitSwitchQuotaVerdict($0.accountID) != .exhausted
        }
        guard let current = currentLimitOfferSource(offer) else { return }
        guard limitSwitchChoice(for: current, candidates: candidates) == offer.choice,
              limitOfferTargetIsAvailable(offer.choice, session: current) else {
            CockpitLimitSwitchOffers.offers[current.id] = nil
            postLimitSwitchNotice(current, failure: String(
                localized: "Das angebotene Zielkonto ist nicht mehr unverändert verfügbar.", bundle: .main,
            ))
            return
        }
        let transition = accountSwitchTransition(current, choice: offer.choice)
        // A deferral (pending original lead input, revoked authorization) keeps the offer for a later click.
        guard await applyLimitSwitch(
            current,
            choice: offer.choice,
            recordsManualModelChoice: true,
            transition: transition,
            authorize: {
                limitOfferExecutionIsAllowed(offer, transition: transition) &&
                    limitOfferTargetIsAvailable(offer.choice, session: current)
            },
        ) else {
            postLimitSwitchNotice(
                current, failure: String(localized: "Wechsel nicht ausgeführt.", bundle: .main), offersSwitch: false,
            )
            return
        }
        if CockpitLimitSwitchOffers.offers[current.id]?.id == id {
            CockpitLimitSwitchOffers.offers[current.id] = nil
        }
    }

    private func currentLimitOfferSource(_ offer: CockpitLimitSwitchOffers.Offer) -> WorkspaceSession? {
        guard CockpitLimitSwitchOffers.offers[offer.source.sessionID]?.id == offer.id,
              let session = windowRegistry.hotSession(for: offer.source.sessionID),
              let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle,
              offer.matches(
                  session, lifecycleID: ObjectIdentifier(lifecycle),
                  processIdentity: CockpitModelCapacityRecovery.identity(session, lifecycle: lifecycle),
                  lastUserKey: lifecycle.lastUserKeystroke,
              ), limitOfferSourceIsAllowed(session, permit: offer.permit) else { return nil }
        return session
    }

    func limitOfferExecutionIsAllowed(
        _ offer: CockpitLimitSwitchOffers.Offer, transition: CockpitAccountSwitchTransition? = nil,
    ) -> Bool {
        guard CockpitLimitSwitchOffers.inFlight.contains(offer.id),
              CockpitLimitSwitchOffers.offers[offer.source.sessionID]?.id == offer.id,
              let session = windowRegistry.hotSession(for: offer.source.sessionID),
              let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle else { return false }
        if let transition {
            guard transition.source.id == offer.source.sessionID,
                  RuntimeSwitchSourceBinding(transition.source) == offer.source,
                  transition.target.accountID == offer.choice.accountID,
                  transition.target.model == offer.choice.model,
                  transition.target.reasoningEffort == offer.choice.effort,
                  accountSwitchIsCurrent(transition) else { return false }
        }
        if lifecycle.isRunning, transition?.moved != true {
            return currentLimitOfferSource(offer) != nil
        }
        // Admission checked the live PID/birth and limit. The existing bulk path now owns its
        // interruption; requiring that PID to stay running would cancel every provider handoff.
        return CockpitClaudeMigration.isRunning
            && (transition?.moved == true || RuntimeSwitchSourceBinding(session) == offer.source)
            && ObjectIdentifier(lifecycle) == offer.lifecycleID && lifecycle.lastUserKeystroke == offer.lastUserKey
            && !Task.isCancelled && CockpitGlobalStopPolicy.shared.isCurrent(offer.permit)
            && !CockpitScopeStopLatch.shared.blocks(session: session.id, project: session.projectID)
            && !userPausedGoal(session)
    }

    private func limitOfferSourceIsAllowed(_ session: WorkspaceSession, permit: CockpitGlobalStopPermit) -> Bool {
        guard !Task.isCancelled, CockpitGlobalStopPolicy.shared.isCurrent(permit),
              !CockpitScopeStopLatch.shared.blocks(session: session.id, project: session.projectID),
              runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true, !userPausedGoal(session)
        else { return false }
        let status = sessionStatus(for: session), reserve = CockpitAccountWorkReserve.shared
        return status == .limited || (reserve.blocked[session.accountID] != nil
            && sourceQuotaIsExhausted(session.accountID)
            && (status.isBusy || reserve.pausedAtReserve.contains(session.id)))
    }

    /// The offer's candidates: other accounts whose reading does not prove exhaustion.
    private func limitOfferCandidates(
        excluding session: WorkspaceSession,
    ) async -> [NewSessionTaskRequest.Candidate] {
        await refreshFallbackGroupCatalogs(sources: [session.accountID])
        return await limitSwitchCandidates().filter {
            $0.accountID != session.accountID && limitSwitchQuotaVerdict($0.accountID) != .exhausted
        }
    }

    /// The offer's retry check is the switch's own startability rule: no second, drifting copy.
    func limitOfferTargetIsAvailable(_ choice: CockpitLimitSwitch.Choice, session: WorkspaceSession) -> Bool {
        limitSwitchCanStart(choice, session: session)
    }
}
