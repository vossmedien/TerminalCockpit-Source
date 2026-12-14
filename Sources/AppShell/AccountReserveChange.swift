import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

/// One account a reserve request may name: Codex/DeepSeek profiles and Claude accounts alike.
struct AccountReserveCandidate: Equatable {
    let id: AccountID
    let alias: String
    let isClaude: Bool
    /// nil means off.
    let current: Int?
}

/// The pure decisions behind `cockpit_account_reserve` and the reserve refusal texts.
enum AccountReserveChange {
    struct Plan: Equatable {
        let account: AccountReserveCandidate
        /// nil switches the reserve off, as the settings' switch does.
        let value: Int?
    }

    /// One exact ID or alias match across both stores; a shared alias is ambiguous, never resolved.
    static func resolve(_ reference: String, among candidates: [AccountReserveCandidate]) -> AccountReserveCandidate? {
        let name = reference.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matches = candidates.filter {
            $0.id.rawValue.uuidString.lowercased() == name || $0.alias.lowercased() == name
        }
        guard !name.isEmpty, matches.count == 1 else { return nil }
        return matches.first
    }

    /// The helper checked the setting when it wrote the request; the user may have revoked it since.
    static func plan(
        _ request: AccountReserveRequest, externalAllowed: Bool, candidates: [AccountReserveCandidate],
    ) -> Result<Plan, NativeControlError> {
        guard externalAllowed else {
            return .failure(NativeControlError("Externe Steuerung ist aus; Arbeitsreserve unverändert."))
        }
        guard AccountReserveRequest.percentRange.contains(request.percent) else {
            return .failure(NativeControlError("Die Arbeitsreserve muss zwischen 0 und 100 Prozent liegen."))
        }
        guard let account = resolve(request.account, among: candidates) else {
            return .failure(NativeControlError(
                "Account nicht eindeutig. Bitte einen vorhandenen Account mit exaktem Namen oder ID nennen.",
            ))
        }
        return .success(Plan(account: account, value: request.percent == 0 ? nil : request.percent))
    }

    static func text(_ percent: Int?) -> String {
        percent.map { "\($0) %" } ?? "aus"
    }

    static func auditLine(_ plan: Plan, agent: String) -> String {
        "\(plan.account.alias): Arbeitsreserve \(text(plan.account.current)) → \(text(plan.value)) "
            + "(per API von \(agent))."
    }

    /// Names the reserve that holds the account instead of a bare "no free quota".
    static func refusal(alias: String?, reservePercent: Int?, remainingPercent: Double?) -> String {
        guard let reservePercent, reservePercent > 0 else {
            return "Der Zielaccount hat kein bestätigtes freies Kontingent oberhalb seiner Reserve."
        }
        let remaining = remainingPercent.map { " (verbleibend \(Int($0.rounded(.down))) %)" }
            ?? " (Kontingent nicht bestätigt)"
        return "Arbeitsreserve \(reservePercent) % von \(alias ?? "dem Zielaccount") blockiert automatische Arbeit"
            + remaining + ". Reserve in den Accounteinstellungen oder per cockpit_account_reserve senken; 0 = aus."
    }
}
