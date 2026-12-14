import CoreDomain
import DesignSystem
import SwiftUI

/// One line of Signal badges under every account: plan capsule, login end, next quota reset and the
/// hand-kept subscription end, which warns seven days ahead. `accountID` makes the end editable.
struct AccountPlanCapsuleView: View {
    let facts: AccountPlanFacts
    var accountID: AccountID?

    /// A minute's tick keeps "Login bis", the reset and the subscription warning current while the
    /// window stays open. Only the read-only badges wrap; the editor exists once, keeping its popover.
    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            HStack(alignment: .top, spacing: CockpitSpacing.small) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: CockpitSpacing.small) { badges(now: context.date) }
                    VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) { badges(now: context.date) }
                }
                subscription(now: context.date)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("accounts.card.plan")
    }

    @ViewBuilder
    private func badges(now: Date) -> some View {
        CockpitSignalBadge(facts.capsuleTitle, systemImage: "creditcard", role: facts.plan == nil ? .muted : .neutral)
        if let login = facts.loginExpiresAt {
            CockpitSignalBadge(
                AccountPlanCapsuleText.login(login, now: now), systemImage: "person.badge.clock",
                role: login <= now ? .error : .neutral,
            )
        }
        if let reset = facts.nextResetAt {
            CockpitSignalBadge(
                AccountPlanCapsuleText.reset(reset, now: now), systemImage: "arrow.counterclockwise", role: .neutral,
            )
        }
    }

    @ViewBuilder
    private func subscription(now: Date) -> some View {
        let state = AccountSubscriptionExpiry.state(facts.subscriptionEndsAt, now: now)
        if let accountID {
            AccountSubscriptionExpiryEditor(accountID: accountID, state: state)
        } else if state != .none {
            AccountSubscriptionExpiryBadge(state: state)
        }
    }
}

/// The subscription end as a badge: quiet while far, a warning within seven days, an error once ended.
struct AccountSubscriptionExpiryBadge: View {
    let state: AccountSubscriptionExpiry.State

    var body: some View {
        switch state {
        case .none:
            CockpitSignalBadge(
                String(localized: "Abo-Ende eintragen", bundle: .main), systemImage: "calendar.badge.plus",
            )
        case let .active(end):
            CockpitSignalBadge(AccountPlanCapsuleText.subscription(state) ?? "", systemImage: "calendar")
                .help(end.formatted(date: .complete, time: .omitted))
        case .endingSoon:
            CockpitSignalBadge(
                AccountPlanCapsuleText.subscription(state) ?? "", systemImage: "calendar.badge.exclamationmark",
                role: .working,
            )
        case .ended:
            CockpitSignalBadge(
                AccountPlanCapsuleText.subscription(state) ?? "", systemImage: "calendar.badge.exclamationmark",
                role: .error,
            )
        }
    }
}

/// The badges' texts, shared by the cards and their tests.
enum AccountPlanCapsuleText {
    static func login(_ end: Date, now: Date) -> String {
        end <= now
            ? String(localized: "Login abgelaufen", bundle: .main)
            : String(localized: "Login bis \(moment(end, now: now))", bundle: .main)
    }

    static func reset(_ reset: Date, now: Date) -> String {
        String(localized: "Reset \(moment(reset, now: now))", bundle: .main)
    }

    static func subscription(_ state: AccountSubscriptionExpiry.State) -> String? {
        switch state {
        case .none:
            nil
        case let .active(end):
            String(localized: "Abo bis \(end.formatted(date: .abbreviated, time: .omitted))", bundle: .main)
        case let .endingSoon(_, daysLeft) where daysLeft == 0:
            String(localized: "Abo endet heute", bundle: .main)
        case let .endingSoon(_, daysLeft) where daysLeft == 1:
            String(localized: "Abo endet morgen", bundle: .main)
        case let .endingSoon(_, daysLeft):
            String(localized: "Abo endet in \(daysLeft) Tagen", bundle: .main)
        case let .ended(end):
            String(localized: "Abo abgelaufen seit \(end.formatted(date: .abbreviated, time: .omitted))", bundle: .main)
        }
    }

    /// Today's moments by time, later ones by day and time.
    private static func moment(_ date: Date, now: Date) -> String {
        Calendar.current.isDate(date, inSameDayAs: now)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }
}
