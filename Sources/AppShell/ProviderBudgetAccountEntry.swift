import CoreDomain
import Foundation

/// Existing API budget identities shown beside native accounts in the account dialog.
/// These entries cannot authenticate or select a Codex session and never carry native credits.
@MainActor
public struct ProviderBudgetAccountEntry: Identifiable {
    public let id: AccountID
    public let title: String
    public let balance: () -> OpenAIAPIManualBalance?
    public let confirm: (String) throws -> OpenAIAPIManualBalance
    public let clear: () -> Void

    public init(
        id: AccountID, title: String, balance: @escaping () -> OpenAIAPIManualBalance?,
        confirm: @escaping (String) throws -> OpenAIAPIManualBalance, clear: @escaping () -> Void,
    ) {
        self.id = id
        self.title = title
        self.balance = balance
        self.confirm = confirm
        self.clear = clear
    }
}

@MainActor
public enum CockpitProviderBudgetAccounts {
    public static var entries: [ProviderBudgetAccountEntry] = []
}

/// Bound by the primary window to its existing usage controller. The changed budget account
/// must be invalidated and read again even when its previous snapshot was still fresh.
@MainActor
public enum CockpitProviderBudgetRefresh {
    public static var refresh: ((AccountID) async -> Void)?

    public static func changed(_ accountID: AccountID) {
        Task { await refresh?(accountID) }
    }
}
