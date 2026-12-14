import CoreDomain
import Foundation
import JevDecisionAdapter

/// Jev as the app composes it: the pinned OpenRouter client, the local shadow log and the keychain key.
/// Nothing is sent until the user opts in globally and per project in the settings.
enum AppDecisionServices {
    static let client: any DecisionService = JevDecisionClient()
    static let log: any DecisionLogging = JevDecisionLog(
        directory: AppRuntimeEnvironment.applicationSupportRoot().appending(
            path: "Decisions",
            directoryHint: .isDirectory,
        ),
    )
    static let keyStatus: @Sendable () -> Bool = {
        // Adopts the user-store key file into the keychain once; then presence is judged as the decisions do.
        let store = JevCredentialStore()
        store.adoptKeyFileIfNeeded()
        return store.usageKey() != nil
    }
}
