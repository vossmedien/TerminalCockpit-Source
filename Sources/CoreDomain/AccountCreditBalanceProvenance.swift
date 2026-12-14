import Foundation

/// Kept separate from native Codex credits and from API money spent. A manual confirmation
/// must never be described as an API-reported current balance or provider availability.
public enum AccountCreditBalanceProvenance: Equatable, Sendable {
    case providerReported
    case manuallyConfirmed(at: Date)
}
