import CompanionFeature
import Foundation
import MacIntegration

extension CockpitSecretStore {
    /// The app's secrets (TC#87) in the data protection keychain, moved once from `UserDefaults.cockpit`.
    /// Like `CockpitPersistenceDefaults.shared`, only the app itself migrates; tests and other bundles
    /// keep them in memory and never touch a keychain. Creating it starts loading every item.
    static let cockpit: CockpitSecretStore = {
        let isApp = Bundle.main.bundleIdentifier?.hasPrefix("de.exampleorg.TerminalCockpit") == true
        let store = isApp
            ? CockpitSecretStore(keychain: .dataProtection(), legacy: .cockpit)
            : CockpitSecretStore(keychain: .memory(), legacy: nil)
        store.prefetch()
        return store
    }()

    func string(_ item: Item) -> String? {
        guard case let .value(data) = current(item) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

extension CompanionChangeTokenStore {
    /// The iPhone zone's change token in the app's keychain (TC#87).
    static func keychain(_ secrets: CockpitSecretStore = .cockpit) -> Self {
        Self(
            load: {
                switch await secrets.value(.companionPhoneToken) {
                case let .value(data): .token(data)
                case .absent: .token(nil)
                case .unavailable: .unavailable
                }
            },
            save: { secrets.set(.companionPhoneToken, $0) },
        )
    }
}
