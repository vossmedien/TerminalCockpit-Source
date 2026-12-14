import CoreDomain
import Foundation

/// Additional admission for new automatic work. Existing account reserves still apply separately.
/// There is no number of concurrent sessions per account (user decision 17.11.2026): starts continue
/// while an account has quota.
public enum AutomaticWorkAdmission {
    /// The rest a new worker of a class needs on an automatically chosen account, so it does not start
    /// where its class foreseeably runs into the limit (user finding 26.10.2026). Ceiling: fixed floors,
    /// not an estimate per task.
    public static let classFloors: [DelegationTaskClass: Int] = [.mechanical: 5, .routine: 10, .demanding: 20]

    /// Never below the user's general minimum, which every later start check applies. A general minimum
    /// of 0 % means "regardless of quota" for every class, so no class floor applies (TC#217).
    public static func minimum(for taskClass: DelegationTaskClass?, general: Int) -> Int {
        guard general > 0 else { return general }
        return max(general, taskClass.flatMap { classFloors[$0] } ?? general)
    }

    public static func refusal(
        remaining: Double?, requiresQuota: Bool = true, minimum: Int = 10,
        creditsAvailable: Bool = false, spendControlReached: Bool = false,
    ) -> String? {
        // A native spend limit holds for per-use logins too, which need no quota reading.
        if spendControlReached {
            return String(
                localized: "Automatische Arbeit zurückgestellt: natives Ausgabenlimit erreicht.",
                bundle: .main,
            )
        }
        guard requiresQuota else { return nil }
        // The caller proves fresh native credits and checks explicit reserves separately.
        // An exhausted included window does not exhaust already owned usage credits.
        if creditsAvailable {
            return nil
        }
        guard let remaining, remaining.isFinite, (0 ... 100).contains(remaining), (0 ... 100).contains(minimum) else {
            return String(
                localized: "Automatische Arbeit zurückgestellt: Kontingent nicht frisch bestätigt.",
                bundle: .main,
            )
        }
        guard remaining > 0, UsageQuota.wholePercent(remaining) >= minimum else {
            return String(
                localized: """
                Automatische Arbeit zurückgestellt: Rest \(UsageQuota.wholePercent(remaining)) % \
                unter der Schwelle \(minimum) %.
                """,
                bundle: .main,
            )
        }
        return nil
    }
}
