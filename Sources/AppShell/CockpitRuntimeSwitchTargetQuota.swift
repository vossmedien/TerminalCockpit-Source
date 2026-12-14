import ClaudeCLIAdapter
import CoreDomain
import Foundation
import SessionFeature
import UsageFeature

/// A switch onto an account its own reading proves used up is refused in prepare, before the source is
/// quiesced: the tile stays as it is, nothing restarts, and the refusal names the account and its reset.
/// #162 (E2E 2012, 26.11.2026): a switch of C9ECA7B2 onto Claude account d9608562 at 0 % stopped the
/// tile twice, met Claude's limit menu and rolled back with only "Ergebnis unbestätigt".
extension CockpitRootView {
    func requireRuntimeSwitchTargetQuota(_ target: SessionRuntimeTarget, now: Date = Date()) throws {
        let account = target.accountID, usage = usageController.state(for: account)
        guard let reset = Self.exhaustedTargetReset(
            target, claude: CockpitUsageBridge.shared.claude[account.rawValue.uuidString], usage: usage,
            credits: CockpitAccountWorkReserve.creditsAvailable(usage), now: now,
        ) else { return }
        let alias = runtimeAccountName(for: target) ?? account.rawValue.uuidString
        throw NativeControlError(Self.exhaustedTargetRefusal(alias: alias, reset: reset))
    }

    /// Only Claude and Codex accounts read windows that hold every model. An OpenCode account's counters
    /// hold only its Go models, never its free ones, and the other providers bill per use.
    nonisolated static func exhaustedTargetReset(
        _ target: SessionRuntimeTarget, claude: ClaudeUsageSnapshot?, usage: AccountUsageState?, credits: Bool,
        now: Date,
    ) -> Date? {
        let reset: Date? = switch target.provider {
        case .claude: claudeExhaustedUntil(claude, model: target.model, now: now)
        case .codex: credits ? nil : exhaustedUntil(usage)
        default: nil
        }
        return reset.flatMap { $0 > now ? $0 : nil }
    }

    nonisolated static func exhaustedTargetRefusal(alias: String, reset: Date) -> String {
        let time = reset.formatted(date: .abbreviated, time: .shortened)
        return "Zielkonto „\(alias)“ hat kein Kontingent mehr (Reset \(time)). "
            + "Nichts umgestellt; die Kachel läuft auf ihrer Quelle weiter."
    }

    /// The latest reset among the used-up windows that hold `model` on a Claude account: the five-hour
    /// window, the week and the model's own week. A used-up window stays used until its reset, so the
    /// reading's age does not weaken it; a window whose reset has passed proves nothing.
    nonisolated static func claudeExhaustedUntil(_ usage: ClaudeUsageSnapshot?, model: String, now: Date) -> Date? {
        guard let usage else { return nil }
        let own = usage.modelWeeks.filter { !$0.key.isEmpty && model.localizedCaseInsensitiveContains($0.key) }
        let windows = [usage.fiveHour, usage.sevenDay].compactMap(\.self) + Array(own.values)
        return windows.filter { $0.applies(at: now) && $0.remainingPercent <= 0 }.compactMap(\.resetsAt).max()
    }
}
